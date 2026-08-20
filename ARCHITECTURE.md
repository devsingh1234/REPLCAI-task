# Architecture Fix: Asynchronous Scaling

link for DFG - https://whimsical.com/divyansh-s-workspace88/async-image-pipeline-data-flow-VL4zEBE4AaTV9we1wkixEv@or4CdLRbgiu2rP2xQPqZNh454QhpGnFVjUuUD2s7k

## Why the current design fails

Chaining three synchronous HTTP calls sums total latency to 15–30s — past
typical timeout thresholds. Every concurrent request holds an open
connection on each hop for the whole chain, so at 1,000 concurrent uploads,
connection pools and memory on API 1–3 exhaust at once, causing 504s and
dropped connections. One slow stage blocks the whole pipeline, and no stage
scales independently.

## Proposed fix

Replace the synchronous chain with a highly available, event-driven pipeline
built on fully managed, regionally-replicated GCP services (Cloud Storage +
Pub/Sub):

1. Frontend gets a GCS **signed URL** from a lightweight endpoint (instant)
   and uploads directly to `raw-uploads` — bypassing the backend.
2. The bucket's **Pub/Sub notification** fires on object-finalize to
   `preprocess-topic`.
3. Each ML stage is an independently autoscaled worker subscribed to its own
   topic/subscription. Since Pub/Sub delivers at-least-once, each worker
   writes to a deterministic path (`{stage}-output/{job_id}.jpg`) and checks
   existence before reprocessing — making every stage safely idempotent
   against redelivery. It reads the prior stage's output, writes to the next
   bucket, and publishes to the next topic.
4. Job state (`queued`/`processing`/`done`/`failed`, output URL) lives in
   **Firestore**, keyed by job ID, updated by each worker.
5. Frontend polls `/status/{job_id}` or attaches a Firestore listener, then
   fetches the result via a signed URL once done.

Each subscription has a dead-letter topic and retry policy, so a failing
stage can't block the queue. Poison messages that exhaust retries are routed
to a dedicated `failed-jobs` bucket (input + error metadata) for review or
reprocessing, and a Cloud Monitoring alert on subscription backlog age flags
stuck jobs automatically. Since each stage scales on its own backlog, a slow
inference step no longer starves pre-processing — the frontend gets an
immediate ack and never blocks on the full pipeline.
