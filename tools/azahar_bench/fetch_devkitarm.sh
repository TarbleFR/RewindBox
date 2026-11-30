#!/bin/bash
# fetch_devkitarm.sh DIR : devkitARM, libctru, citro3d and picasso from the official
# devkitpro/devkitarm image on Docker Hub (layers fetched with curl and unpacked, no Docker
# daemon, nothing executed), into DIR/rootfs/opt/devkitpro.
set -e
DIR=$1; mkdir -p "$DIR/rootfs"; cd "$DIR"
TOKEN=$(curl -s "https://auth.docker.io/token?service=registry.docker.io&scope=repository:devkitpro/devkitarm:pull" | python3 -c "import sys,json;print(json.load(sys.stdin)['token'])")
D=$(curl -s -H "Authorization: Bearer $TOKEN" -H "Accept: application/vnd.oci.image.index.v1+json" https://registry-1.docker.io/v2/devkitpro/devkitarm/manifests/latest | python3 -c "import sys,json;m=json.load(sys.stdin);print([x['digest'] for x in m['manifests'] if x.get('platform',{}).get('architecture')=='amd64'][0])")
curl -s -H "Authorization: Bearer $TOKEN" -H "Accept: application/vnd.oci.image.manifest.v1+json" https://registry-1.docker.io/v2/devkitpro/devkitarm/manifests/$D | python3 -c "import sys,json;[print(l['digest']) for l in json.load(sys.stdin)['layers']]" | while read dg; do
  curl -sL -H "Authorization: Bearer $TOKEN" https://registry-1.docker.io/v2/devkitpro/devkitarm/blobs/$dg -o layer.tgz
  echo "$dg $(sha256sum layer.tgz | cut -c1-64)"
  tar -xzf layer.tgz -C rootfs --exclude='dev/*' 2>/dev/null || true
  rm -f layer.tgz
done
