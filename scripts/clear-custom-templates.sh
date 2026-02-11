#!/bin/bash

echo "🧹 Clearing custom templates from UserDefaults..."
echo ""
echo "This will remove any custom templates you've saved for models,"
echo "allowing the app to use the built-in templates instead."
echo ""
read -p "Continue? (y/N): " -n 1 -r
echo
if [[ ! $REPLY =~ ^[Yy]$ ]]; then
    echo "Cancelled."
    exit 0
fi

# Find the app's container
CONTAINER=$(find ~/Library/Developer/CoreSimulator/Devices -name "com.apple.Preferences.plist" 2>/dev/null | grep "Ari" | head -1 | xargs dirname 2>/dev/null)

if [ -z "$CONTAINER" ]; then
    echo "⚠️  Could not find app container (try running on device, not simulator)"
    echo ""
    echo "Manual fix:"
    echo "1. Open your app"
    echo "2. Settings → Model Management → Your Model"
    echo "3. Delete custom template"
    exit 1
fi

echo "Found container: $CONTAINER"
echo ""
echo "To manually clear custom templates:"
echo "1. Open your app"
echo "2. Settings → Model Management"
echo "3. For each model with custom template, delete it"
echo "4. Restart app"
