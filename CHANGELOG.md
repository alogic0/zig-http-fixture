# Changelog

## 0.1.0

Initial concurrent loopback fixture core: bounded requests and complete responses,
request-scoped storage, optional owned observations, finite deadlines and joined
cleanup. Includes a protocol adapter boundary, real-socket ownership/failure tests,
a finite example and an independent archive-package consumer.

Only close-after-response HTTP is delivered. Provider verification and each
application's adoption remain separate acceptance records.
