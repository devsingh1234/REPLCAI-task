terraform {
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 5.0"
    }
  }
}

locals {
  project = "your-gcp-project-id"
  region  = "us-central1"
}

# ---------------------------------------------------------------------------
# Networking — private VPC for the pipeline. Not required for GCS/Pub/Sub
# themselves (fully managed, reached via IAM), but provisioned so that
# workers/connectors needing private access to these services (e.g. a
# Serverless VPC Connector for Cloud Run, or future GKE nodes) have an
# isolated network to sit in rather than using the default VPC.
# ---------------------------------------------------------------------------

resource "google_compute_network" "pipeline_vpc" {
  name                    = "image-pipeline-vpc"
  auto_create_subnetworks = false
}

resource "google_compute_subnetwork" "pipeline_subnet" {
  name                     = "image-pipeline-subnet"
  network                  = google_compute_network.pipeline_vpc.id
  region                   = local.region
  ip_cidr_range            = "10.10.0.0/24"
  private_ip_google_access = true # lets private resources reach GCS/Pub/Sub APIs
}

resource "google_vpc_access_connector" "pipeline_connector" {
  name          = "pipeline-vpc-connector"
  region        = local.region
  network       = google_compute_network.pipeline_vpc.name
  ip_cidr_range = "10.10.1.0/28"
}

resource "google_compute_firewall" "allow_internal" {
  name    = "allow-internal"
  network = google_compute_network.pipeline_vpc.name

  allow {
    protocol = "tcp"
    ports    = ["0-65535"]
  }
  allow {
    protocol = "udp"
    ports    = ["0-65535"]
  }
  source_ranges = ["10.10.0.0/24"]
}

# ---------------------------------------------------------------------------
# Storage buckets — one per pipeline stage
# ---------------------------------------------------------------------------

resource "google_storage_bucket" "raw_uploads" {
  name                        = "${local.project}-raw-uploads"
  location                    = local.region
  uniform_bucket_level_access = true
  lifecycle_rule {
    condition { age = 7 }
    action { type = "Delete" }
  }
}

resource "google_storage_bucket" "preprocessed" {
  name                        = "${local.project}-preprocessed"
  location                    = local.region
  uniform_bucket_level_access = true
}

resource "google_storage_bucket" "inferred" {
  name                        = "${local.project}-inferred"
  location                    = local.region
  uniform_bucket_level_access = true
}

resource "google_storage_bucket" "results" {
  name                        = "${local.project}-results"
  location                    = local.region
  uniform_bucket_level_access = true
}

# Holds the input + metadata for jobs that exhausted retries (dead-lettered)
# or were detected stuck, for manual review or reprocessing.
resource "google_storage_bucket" "failed_jobs" {
  name                        = "${local.project}-failed-jobs"
  location                    = local.region
  uniform_bucket_level_access = true
  lifecycle_rule {
    condition { age = 30 }
    action { type = "Delete" }
  }
}

# ---------------------------------------------------------------------------
# Pub/Sub topics — one per stage transition, plus a shared dead-letter topic
# ---------------------------------------------------------------------------

resource "google_pubsub_topic" "preprocess_topic" {
  name = "preprocess-topic"
}

resource "google_pubsub_topic" "inference_topic" {
  name = "inference-topic"
}

resource "google_pubsub_topic" "postprocess_topic" {
  name = "postprocess-topic"
}

resource "google_pubsub_topic" "dead_letter_topic" {
  name = "pipeline-dead-letter-topic"
}

# ---------------------------------------------------------------------------
# Subscriptions — each stage's worker pulls from its own subscription
# ---------------------------------------------------------------------------

resource "google_pubsub_subscription" "preprocess_sub" {
  name  = "preprocess-sub"
  topic = google_pubsub_topic.preprocess_topic.id

  ack_deadline_seconds = 60

  retry_policy {
    minimum_backoff = "10s"
    maximum_backoff = "60s"
  }

  dead_letter_policy {
    dead_letter_topic     = google_pubsub_topic.dead_letter_topic.id
    max_delivery_attempts = 5
  }
}

resource "google_pubsub_subscription" "inference_sub" {
  name  = "inference-sub"
  topic = google_pubsub_topic.inference_topic.id

  ack_deadline_seconds = 60

  retry_policy {
    minimum_backoff = "10s"
    maximum_backoff = "60s"
  }

  dead_letter_policy {
    dead_letter_topic     = google_pubsub_topic.dead_letter_topic.id
    max_delivery_attempts = 5
  }
}

resource "google_pubsub_subscription" "postprocess_sub" {
  name  = "postprocess-sub"
  topic = google_pubsub_topic.postprocess_topic.id

  ack_deadline_seconds = 60

  retry_policy {
    minimum_backoff = "10s"
    maximum_backoff = "60s"
  }

  dead_letter_policy {
    dead_letter_topic     = google_pubsub_topic.dead_letter_topic.id
    max_delivery_attempts = 5
  }
}

# ---------------------------------------------------------------------------
# GCS -> Pub/Sub notifications, wiring each bucket's object-finalize event
# to the topic that kicks off the next stage
# ---------------------------------------------------------------------------

# Cloud Storage's service agent needs publish rights on each target topic
data "google_storage_project_service_account" "gcs_account" {}

resource "google_pubsub_topic_iam_member" "gcs_publish_preprocess" {
  topic  = google_pubsub_topic.preprocess_topic.id
  role   = "roles/pubsub.publisher"
  member = "serviceAccount:${data.google_storage_project_service_account.gcs_account.email_address}"
}

resource "google_pubsub_topic_iam_member" "gcs_publish_inference" {
  topic  = google_pubsub_topic.inference_topic.id
  role   = "roles/pubsub.publisher"
  member = "serviceAccount:${data.google_storage_project_service_account.gcs_account.email_address}"
}

resource "google_pubsub_topic_iam_member" "gcs_publish_postprocess" {
  topic  = google_pubsub_topic.postprocess_topic.id
  role   = "roles/pubsub.publisher"
  member = "serviceAccount:${data.google_storage_project_service_account.gcs_account.email_address}"
}

resource "google_storage_notification" "raw_uploads_notification" {
  bucket         = google_storage_bucket.raw_uploads.name
  topic          = google_pubsub_topic.preprocess_topic.id
  payload_format = "JSON_API_V1"
  event_types    = ["OBJECT_FINALIZE"]
  depends_on     = [google_pubsub_topic_iam_member.gcs_publish_preprocess]
}

resource "google_storage_notification" "preprocessed_notification" {
  bucket         = google_storage_bucket.preprocessed.name
  topic          = google_pubsub_topic.inference_topic.id
  payload_format = "JSON_API_V1"
  event_types    = ["OBJECT_FINALIZE"]
  depends_on     = [google_pubsub_topic_iam_member.gcs_publish_inference]
}

resource "google_storage_notification" "inferred_notification" {
  bucket         = google_storage_bucket.inferred.name
  topic          = google_pubsub_topic.postprocess_topic.id
  payload_format = "JSON_API_V1"
  event_types    = ["OBJECT_FINALIZE"]
  depends_on     = [google_pubsub_topic_iam_member.gcs_publish_postprocess]
}

# ---------------------------------------------------------------------------
# Firestore — job status tracking, polled/listened to by the frontend
# ---------------------------------------------------------------------------

resource "google_firestore_database" "job_status_db" {
  name        = "(default)"
  location_id = local.region
  type        = "FIRESTORE_NATIVE"
}

# ---------------------------------------------------------------------------
# Monitoring — alert on stale backlog per stage (a message sitting unacked
# too long signals a stuck/dead worker). Fires into a Pub/Sub topic that a
# lightweight function subscribes to for automated reprocessing/escalation.
# ---------------------------------------------------------------------------

resource "google_pubsub_topic" "alerting_topic" {
  name = "pipeline-stuck-job-alerts"
}

resource "google_monitoring_notification_channel" "stuck_job_channel" {
  display_name = "Pipeline Stuck Job Alerts"
  type         = "pubsub"
  labels = {
    topic = google_pubsub_topic.alerting_topic.id
  }
}

resource "google_monitoring_alert_policy" "preprocess_backlog_age" {
  display_name = "preprocess-sub oldest unacked message age"
  combiner      = "OR"

  conditions {
    display_name = "oldest_unacked_message_age too high"
    condition_threshold {
      filter          = "resource.type=\"pubsub_subscription\" AND resource.label.subscription_id=\"${google_pubsub_subscription.preprocess_sub.name}\" AND metric.type=\"pubsub.googleapis.com/subscription/oldest_unacked_message_age\""
      comparison      = "COMPARISON_GT"
      threshold_value = 60 # seconds — tune against per-stage SLA budget
      duration        = "60s"
      aggregations {
        alignment_period   = "60s"
        per_series_aligner = "ALIGN_MAX"
      }
    }
  }

  notification_channels = [google_monitoring_notification_channel.stuck_job_channel.id]
}

resource "google_monitoring_alert_policy" "inference_backlog_age" {
  display_name = "inference-sub oldest unacked message age"
  combiner      = "OR"

  conditions {
    display_name = "oldest_unacked_message_age too high"
    condition_threshold {
      filter          = "resource.type=\"pubsub_subscription\" AND resource.label.subscription_id=\"${google_pubsub_subscription.inference_sub.name}\" AND metric.type=\"pubsub.googleapis.com/subscription/oldest_unacked_message_age\""
      comparison      = "COMPARISON_GT"
      threshold_value = 60
      duration        = "60s"
      aggregations {
        alignment_period   = "60s"
        per_series_aligner = "ALIGN_MAX"
      }
    }
  }

  notification_channels = [google_monitoring_notification_channel.stuck_job_channel.id]
}

resource "google_monitoring_alert_policy" "postprocess_backlog_age" {
  display_name = "postprocess-sub oldest unacked message age"
  combiner      = "OR"

  conditions {
    display_name = "oldest_unacked_message_age too high"
    condition_threshold {
      filter          = "resource.type=\"pubsub_subscription\" AND resource.label.subscription_id=\"${google_pubsub_subscription.postprocess_sub.name}\" AND metric.type=\"pubsub.googleapis.com/subscription/oldest_unacked_message_age\""
      comparison      = "COMPARISON_GT"
      threshold_value = 60
      duration        = "60s"
      aggregations {
        alignment_period   = "60s"
        per_series_aligner = "ALIGN_MAX"
      }
    }
  }

  notification_channels = [google_monitoring_notification_channel.stuck_job_channel.id]
}
