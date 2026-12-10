#!/bin/sh
# Xcode Cloud: runs after xcodebuild. For an archive, fail the run if the signed product carries aps-environment=development.
if [ "$CI_XCODEBUILD_ACTION" = "archive" ] && [ -n "$CI_ARCHIVE_PATH" ] && [ -d "$CI_ARCHIVE_PATH" ]; then
    "$CI_PRIMARY_REPOSITORY_PATH/scripts/check-aps-environment.sh" --expect production "$CI_ARCHIVE_PATH" || {
        echo "error: the archive's push entitlement is not production"; exit 1; }
fi
exit 0
