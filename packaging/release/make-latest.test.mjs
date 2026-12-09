import { test } from 'node:test'
import assert from 'node:assert/strict'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { createHash } from 'node:crypto'
import { makeLatest } from './make-latest.mjs'

function dist(files) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'make-latest-'))
  for (const [name, body] of Object.entries(files)) fs.writeFileSync(path.join(dir, name), body)
  return dir
}

test('lists every release file with its size, hash and GitHub link', () => {
  const dir = dist({
    'Canvelis-x86_64.AppImage': 'appimage',
    'canvelis-0.3.0-linux-x64.tar.gz': 'tar',
    'canvelis-0.3.0-linux-amd64.deb': 'deb',
    'canvelis-0.3.0-windows-x64-setup.exe': 'setup',
    'canvelis-0.3.0-windows-x64.zip': 'zip',
    'canvelis-0.3.0-android.apk': 'apk',
    'notes.txt': 'ignored',
  })
  const latest = makeLatest('0.3.0', dir, { published: '2026-12-20' })
  assert.equal(latest.schema, 1)
  assert.equal(latest.notesUrl, 'https://github.com/Soliman-Elhassanein/canvelis/releases/tag/v0.3.0')
  assert.deepEqual(Object.keys(latest.files).sort(),
    ['android-apk', 'linux-appimage', 'linux-deb', 'linux-tarball', 'windows-installer', 'windows-zip'])
  const appimage = latest.files['linux-appimage']
  assert.equal(appimage.url, 'https://github.com/Soliman-Elhassanein/canvelis/releases/download/v0.3.0/Canvelis-x86_64.AppImage')
  assert.equal(appimage.size, 8)
  assert.equal(appimage.sha256, createHash('sha256').update('appimage').digest('hex'))
  fs.rmSync(dir, { recursive: true })
})

test('a test base replaces the GitHub download folder', () => {
  const dir = dist({ 'canvelis-0.0.2-linux-amd64.deb': 'deb' })
  const latest = makeLatest('0.0.2', dir, { base: 'http://127.0.0.1:8787/' })
  assert.equal(latest.files['linux-deb'].url, 'http://127.0.0.1:8787/canvelis-0.0.2-linux-amd64.deb')
  fs.rmSync(dir, { recursive: true })
})

test('refuses bad versions, empty folders and two files for one package', () => {
  const empty = dist({})
  assert.throws(() => makeLatest('v1.0', empty), /major\.minor\.patch/)
  assert.throws(() => makeLatest('1.0.0', empty), /No release files/)
  const twice = dist({ 'canvelis-1.0.0-android.apk': 'a', 'canvelis-1.0.1-android.apk': 'b' })
  assert.throws(() => makeLatest('1.0.0', twice), /Two files for android-apk/)
  fs.rmSync(empty, { recursive: true })
  fs.rmSync(twice, { recursive: true })
})
