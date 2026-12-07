import { describe, expect, it } from 'vitest'
import { readFileSync } from 'node:fs'

const specifier = 'node:url'
const { fileURLToPath } = await import(/* @vite-ignore */ specifier)

const ROOT = new URL('..', import.meta.url)

const read = (path) => readFileSync(fileURLToPath(new URL(path, ROOT)), 'utf8')

const NAME_SOURCES = [
  ['src-tauri/tauri.conf.json', 'Desktop AI Installer'],
  ['src-tauri/Cargo.toml', 'Desktop AI Installer'],
  ['src/i18n/en.json', 'Desktop AI Installer'],
  ['src/i18n/fr.json', 'Desktop AI Installer'],
  ['README.md', 'Desktop AI Installer'],
  ['index.html', 'Desktop AI Installer'],
  ['pages/index.html', 'Desktop AI Installer'],
  ['.github/workflows/release.yml', 'Desktop AI Installer'],
  ['src-cli/install.sh', 'Desktop AI terminal installer'],
]

const IDENTIFIERS = [
  ['src-tauri/tauri.conf.json', '"identifier": "ch.epfl.enac.desktop-ai-installer"'],
  ['src-tauri/Cargo.toml', 'name = "desktop-ai-installer"'],
  ['src-tauri/Cargo.toml', 'name = "desktop_ai_installer_lib"'],
  ['src-tauri/src/main.rs', 'desktop_ai_installer_lib::run()'],
  ['package.json', '"name": "desktop-ai-installer"'],
  ['src-tauri/src/util.rs', '"Desktop-AI-Installer/"'],
  ['src-tauri/src/util.rs', 'desktop-ai-installer-'],
  ['src-tauri/src/portal.rs', '"desktop-ai-installer/"'],
  ['src-cli/install.sh', 'desktop-ai-installer-cli'],
]

describe('the product name', () => {
  it.each(NAME_SOURCES)('%s carries %s', (path, wording) => {
    expect(read(path)).toContain(wording)
  })

  it.each(IDENTIFIERS)('%s carries %s', (path, wording) => {
    expect(read(path)).toContain(wording)
  })
})
