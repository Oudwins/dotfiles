---
name: temp-bucket
description: use to pass a file to or from another service, or to keep any file around for a few days
---

# Temp bucket

`temp` is a private bucket, reached with `rc` through the alias `s3`. Files are
deleted a few days after they were last written, so keep nothing there you
need later.

```bash
# Upload a file; the key is the path after s3/temp/.
rc put ./report.pdf s3/temp/hermes/report.pdf

# Download one.
rc get s3/temp/hermes/report.pdf ./report.pdf

# List, and delete.
rc object list -r s3/temp/hermes/
rc object remove s3/temp/hermes/report.pdf
```
