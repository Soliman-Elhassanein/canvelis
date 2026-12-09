#!/usr/bin/env node
// Writes <dist-dir>/latest.json, the release list the app's updater reads, from the built files.
// Usage: node packaging/release/make-latest.mjs <version> <dist-dir> [--base <download-url-prefix>]
import fs from 'node:fs'
import path from 'node:path'
import { createHash } from 'node:crypto'
import { fileURLToPath } from 'node:url'

const REPO = 'https://github.com/Soliman-Elhassanein/canvelis'

export const PACKAGES = [
  ['windows-installer', /-windows-x64-setup\.exe$/],
  ['windows-zip', /-windows-x64\.zip$/],
  ['linux-appimage', /^Canvelis-x86_64\.AppImage$/],
  ['linux-tarball', /-linux-x64\.tar\.gz$/],
  ['linux-deb', /-linux-amd64\.deb$/],
  ['android-apk', /-android\.apk$/],
  ['macos-zip', /-macos\.zip$/],
]

function sha256(file) {
  const hash = createHash('sha256')
  const fd = fs.openSync(file, 'r')
  const buffer = Buffer.alloc(1 << 20)
  try {
    for (let n; (n = fs.readSync(fd, buffer, 0, buffer.length, null)) > 0;) hash.update(buffer.subarray(0, n))
  } finally {
    fs.closeSync(fd)
  }
  return hash.digest('hex')
}

export function makeLatest(version, dist, { base, published = new Date().toISOString().slice(0, 10) } = {}) {
  if (!/^\d+\.\d+\.\d+$/.test(version)) throw new Error(`Version must be major.minor.patch, got "${version}"`)
  const prefix = base ?? `${REPO}/releases/download/v${version}/`
  const files = {}
  for (const name of fs.readdirSync(dist).sort()) {
    const match = PACKAGES.find(([, pattern]) => pattern.test(name))
    if (!match) continue
    const [key] = match
    if (files[key]) throw new Error(`Two files for ${key}: ${files[key].url} and ${name}`)
    const file = path.join(dist, name)
    files[key] = { url: prefix + encodeURIComponent(name), size: fs.statSync(file).size, sha256: sha256(file) }
  }
  if (!Object.keys(files).length) throw new Error(`No release files found in ${dist}`)
  return { schema: 1, version, published, notesUrl: `${REPO}/releases/tag/v${version}`, files }
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === fs.realpathSync(fileURLToPath(import.meta.url))) {
  const [version, dist, ...rest] = process.argv.slice(2)
  const baseAt = rest.indexOf('--base')
  const base = baseAt >= 0 ? rest[baseAt + 1] : undefined
  if (!version || !dist || (baseAt >= 0 && !base)) {
    console.error('Usage: node packaging/release/make-latest.mjs <version> <dist-dir> [--base <url-prefix>]')
    process.exit(1)
  }
  const latest = makeLatest(version, dist, { base })
  fs.writeFileSync(path.join(dist, 'latest.json'), JSON.stringify(latest, null, 2) + '\n')
  console.log(`Wrote latest.json for ${version}: ${Object.keys(latest.files).join(', ')}`)
}
