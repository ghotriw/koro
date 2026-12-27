#!/bin/sh
# Builds the app alone, with the core that scripts/build-android.sh built last.
set -e
cd "$(dirname "$0")/../android"
export JAVA_HOME=${JAVA_HOME:-/opt/homebrew/opt/openjdk} ANDROID_HOME=${ANDROID_HOME:-$HOME/Library/Android/sdk}
./gradlew --quiet :app:assembleRelease
