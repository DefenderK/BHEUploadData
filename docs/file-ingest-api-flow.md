# BloodHound Enterprise file-ingest API flow

This document explains the BloodHound Enterprise (BHE) API requests and local
file-handling sequence used by `Invoke-BHEUploadData.ps1`.

The important distinction is that the uploader manages two related lifecycles:

1. Transferring one or more ZIP files into a BHE upload job.
2. The asynchronous validation, ingestion, and analysis BHE performs after the
   upload job is closed.

Those lifecycles do not finish at the same time.

```text
Input ZIP files
   |
   +-- Validate and calculate SHA-256
   |
   +-- POST /api/v2/file-upload/start          -> 201 + job ID
   |
   +-- POST /api/v2/file-upload/{job_id}       -> 202 for each ZIP
   |
   +-- POST /api/v2/file-upload/{job_id}/end   -> 200
   |
   +-- Record successful transfer(s)
   +-- Copy and verify CompletedFolder file(s)
   `-- Delete verified input copies

Inside BHE after the job is closed:

Validate -> Ingest -> Analyze -> Complete / Partial / Invalid / Failed
```

## APIs used

All paths are relative to the BHE tenant URL configured as `BaseUri`.

| Operation | Request | Expected response | Purpose |
| --- | --- | --- | --- |
| Create an upload job | `POST /api/v2/file-upload/start` | `201 Created` with a job ID | Creates the container that will receive one or more ZIP files |
| Add a ZIP to the job | `POST /api/v2/file-upload/{job_id}` | `202 Accepted` | Streams one ZIP as the request body |
| Close the upload job | `POST /api/v2/file-upload/{job_id}/end` | `200 OK` | Signals that all intended files have been added |

Each request uses BHE signed API-token authentication. The uploader does not
use an interactive login or store a BHE username and password.

## 1. Local discovery and validation

Before contacting BHE, the script scans `InputFolder` for `.zip` files. It
ignores files newer than `MinFileAgeMinutes` and opens each candidate without
permitting another writer. It confirms that the archive is readable and
contains at least one JSON file, then calculates its SHA-256 digest.

The state file is checked before any API work. Deduplication is content-based,
so renaming or copying an already uploaded ZIP does not make it new. Previously
recorded paths are skipped cheaply, while renamed files are hashed to detect
duplicate content. No more than `MaxFilesPerRun` new ZIPs are selected.

The process that populates `InputFolder` should write an incoming file with a
temporary extension such as `.partial`, then rename it to `.zip` only after the
copy is complete. This is especially important when `InputFolder` is an SMB
share.

## 2. Create the upload job

The script sends an empty-body request:

```http
POST /api/v2/file-upload/start
```

A successful `201 Created` response contains the numeric job ID used by the
remaining requests:

```json
{
  "data": {
    "id": 12345
  }
}
```

With `BatchUploadEnabled` set to `false`, the script creates one job for every
selected ZIP. When it is `true`, the script creates one job for the entire
selected batch. If job creation fails, no file content has been sent and all
source ZIPs remain in the input folder.

## 3. Upload the ZIP file or files

Each ZIP is streamed as the raw request body:

```http
POST /api/v2/file-upload/12345
Content-Type: application/zip
X-File-Upload-Name: sharphound-output.zip

<raw ZIP bytes>
```

This is not a multipart form upload. A successful request returns
`202 Accepted`. This means BHE accepted the file into the upload job; it does
not mean the job is closed or that graph processing is complete.

Per-file mode uploads one ZIP to its job. Batch mode repeats this request for
each selected ZIP using the same job ID. A batch contains at most
`MaxFilesPerRun` files.

If an upload fails in per-file mode, that ZIP remains unrecorded and unmoved so
a later run can retry it. Other files selected by the same scheduled run are
handled by their own jobs.

If any upload fails in batch mode, the script does not call the end endpoint,
record any member of that batch as complete, or move any batch files. The whole
set remains available for a later scheduled run. The incomplete BHE upload job
may remain visible in File Ingest history.

## 4. Close the upload job

After every intended file receives `202 Accepted`, the script sends:

```http
POST /api/v2/file-upload/12345/end
```

A successful `200 OK` tells BHE that no more files will be added to that job.
This is the point at which the uploader considers the transfer successful. An
end-request failure leaves the source files in place and does not record or
move them.

There is a small at-least-once delivery edge case. If BHE closes a job
successfully but the network response is lost, the script cannot know that it
succeeded and may upload those files again on a later run. This behavior favors
avoiding silent data loss over attempting exactly-once delivery.

## 5. Signed API authentication

All three request types are independently signed using the BHE API token key.
Each request sends:

```http
Authorization: bhesignature <token-id>
RequestDate: <UTC timestamp>
Signature: <base64 HMAC>
```

The chained HMAC covers the HTTP method and API path, the request time, and the
request body. Start and end requests sign an empty body. Each upload request
signs the exact ZIP bytes being transmitted. If the body, path, method, or time
is altered, BHE rejects the signature.

The ZIP is hashed again immediately before transmission. The script refuses to
send it if it changed after discovery.

Store the token ID and token key using the credential method described in the
main README. Do not place either value in the JSON configuration file.

## 6. Durable state and completed-folder processing

Only after the end request succeeds does the script add the uploaded files to
its durable state. In batch mode, all batch entries are written together before
any file is moved. Every entry contains its SHA-256 digest, original path, job
ID, upload time, planned completed path, and move status.

When `CompletedFolder` is configured, each state entry is initially saved with
`move_status` set to `pending`. The script then:

1. Copies the ZIP to a unique `.partial` file in `CompletedFolder`.
2. Calculates the copied file's SHA-256 digest.
3. Confirms that it matches the uploaded source digest.
4. Renames the temporary file to the final `.zip` filename.
5. Deletes the input copy.
6. Changes the state entry to `move_status: completed`.

This copy-verify-delete sequence works across local volumes and SMB shares,
where a direct filesystem move may not be atomic. Existing completed files are
never overwritten. A filename collision receives a name containing the BHE job
ID.

If a completed-folder operation fails, its state remains pending. The next run
retries only the move; it does not upload that ZIP again. Pending moves are
processed before new uploads to keep the input folder and state ledger
consistent.

## 7. Asynchronous BHE processing

Closing the upload job allows BHE to continue processing independently of this
script. File Ingest can subsequently report states such as `Ingesting`,
`Analyzing`, `Invalid`, `Failed`, or `Complete`.

A ZIP appearing in `CompletedFolder` therefore means:

> BHE accepted the ZIP and successfully closed its upload job.

It does not necessarily mean:

> BHE finished ingesting and analyzing every record in that ZIP.

Use **Administration > Data Collection > File Ingest** in BHE as the
authoritative location for the downstream processing result.

## Per-file and batch mode comparison

| Setting | BHE job behavior | Failure isolation |
| --- | --- | --- |
| `"BatchUploadEnabled": false` | One complete start/upload/end sequence per ZIP | A failed ZIP does not prevent later selected ZIPs from using their own jobs |
| `"BatchUploadEnabled": true` | One start request, one upload request per selected ZIP, and one end request | The selected batch is recorded and moved only after every upload and the end request succeed |

Per-file mode is the conservative default and makes each BHE File Ingest entry
correspond to one source archive. Batch mode reduces the number of upload jobs
when many ZIPs arrive together.

## Official API references

- [Use the BloodHound API and signed requests](https://bloodhound.specterops.io/reference/overview)
- [Create a file-upload job](https://bloodhound.specterops.io/reference/collection-uploads/create-file-upload-job)
- [Upload a file to a job](https://bloodhound.specterops.io/reference/collection-uploads/upload-file-to-job)
- [End a file-upload job](https://bloodhound.specterops.io/reference/collection-uploads/end-file-upload-job)
- [Monitor collection and File Ingest](https://bloodhound.specterops.io/collect-data/enterprise-collection/monitor)
