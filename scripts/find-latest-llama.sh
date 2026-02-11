#!/bin/bash

echo "🔍 Finding latest llama.cpp XCFramework releases..."
echo ""

# Fetch latest releases and check for XCFramework
curl -s "https://api.github.com/repos/ggml-org/llama.cpp/releases?per_page=10" | \
    python3 -c "
import sys, json
releases = json.load(sys.stdin)
found = 0
for release in releases:
    tag = release.get('tag_name', '')
    assets = release.get('assets', [])
    for asset in assets:
        if 'xcframework.zip' in asset.get('name', ''):
            url = asset.get('browser_download_url', '')
            size_mb = asset.get('size', 0) / (1024 * 1024)
            print(f'✅ {tag} - {url} ({size_mb:.1f} MB)')
            found += 1
            break
    if found >= 5:
        break
if found == 0:
    print('❌ No XCFramework releases found')
"

echo ""
echo "To update, run:"
echo "  ./scripts/update-llama.sh <build-number>"
