#!/bin/sh
# Xcode Cloud: runs after xcodebuild. The archive itself may be signed for development; the App Store export is the product that
# ships, so that is what is checked: fail the run if it carries aps-environment other than production.
if [ "$CI_XCODEBUILD_ACTION" = "archive" ] && [ -n "$CI_APP_STORE_SIGNED_APP_PATH" ] && [ -e "$CI_APP_STORE_SIGNED_APP_PATH" ]; then
    "$CI_PRIMARY_REPOSITORY_PATH/scripts/check-aps-environment.sh" --expect production "$CI_APP_STORE_SIGNED_APP_PATH" || {
        echo "error: the exported app's push entitlement is not production"; exit 1; }
fi
exit 0
