#!/usr/bin/env bash
# Build and install on the iPhone with the iOS-App-Deploy project; see --help.
exec ios-deploy run trace "$@"
