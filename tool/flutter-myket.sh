#!/bin/sh
# Keep mirror selection local to this invocation; the lockfile remains in use.
export PUB_HOSTED_URL=https://pub.myket.ir
export FLUTTER_STORAGE_BASE_URL=https://pub.myket.ir
exec "${FLUTTER_BIN:-flutter}" "$@"
