// Writes the licence texts of everything compiled into the server, for the image.
// Usage: node server/licenses.mjs <output file>
import { execFileSync } from 'node:child_process'
import { existsSync, readFileSync, readdirSync, writeFileSync } from 'node:fs'
import { dirname, join } from 'node:path'

const run = (command, ...args) =>
  execFileSync(command, args, { encoding: 'utf8', maxBuffer: 1 << 28 })

const host = /^host: (.+)$/m.exec(run('rustc', '-vV'))[1]
const metadata = JSON.parse(
  run('cargo', 'metadata', '--format-version=1', '--locked', `--filter-platform=${host}`),
)
const nodes = new Map(metadata.resolve.nodes.map((node) => [node.id, node]))
const wanted = new Set()
const visit = (id) => {
  if (wanted.has(id)) return
  wanted.add(id)
  for (const { pkg, dep_kinds: kinds } of nodes.get(id).deps) {
    if (kinds.some(({ kind }) => kind === null)) visit(pkg)
  }
}
visit(metadata.packages.find(({ name }) => name === 'photo-server').id)

const texts = new Map()
const add = (name, text) => texts.set(text, [...(texts.get(text) ?? []), name])
const inFolder = (folder) =>
  readdirSync(folder, { recursive: true, withFileTypes: true })
    .filter((entry) => entry.isFile() && /^((un)?licen[cs]e|copying|copyright|notice)/i.test(entry.name))
    .filter(({ name }) => !/\.(rs|c|h|py|pl|html|toml)$/.test(name))
    .map((entry) => join(entry.parentPath, entry.name))
for (const { name, version, license, source, manifest_path: manifest } of metadata.packages
  .filter(({ id }) => wanted.has(id))
  .sort((a, b) => (a.name < b.name ? -1 : 1))) {
  if (!source) continue
  let files = inFolder(dirname(manifest)).sort()
  if (files.length === 0) {
    // Of several licences to choose from, one is enough.
    files = license
      .split(/ OR |\//)
      .map((choice) => join('scripts/license-texts', `${choice}.txt`))
      .filter((path) => existsSync(path))
      .slice(0, 1)
  }
  if (files.length === 0) throw new Error(`no licence text for ${name} ${version} (${license})`)
  for (const file of files) {
    add(`${name} ${version} (${license})`, readFileSync(file, 'utf8').replaceAll('\r\n', '\n').trim())
  }
}
const library = join(run('rustc', '--print', 'sysroot').trim(), 'share/doc/rust/COPYRIGHT-library.html')
add(
  'Rust standard library (MIT OR Apache-2.0)',
  readFileSync(library, 'utf8')
    .replace(/<(head|style|script)\b.*?<\/\1>/gs, '')
    .replace(/<[^>]+>/g, '')
    .replace(/&#(\d+);/g, (_, code) => String.fromCodePoint(Number(code)))
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&quot;', '"')
    .replaceAll('&amp;', '&')
    .replace(/\n\s*\n+/g, '\n\n')
    .trim(),
)

const line = '-'.repeat(72)
const output = [
  'This server is free software under the GNU Affero General Public License, version 3',
  '(AGPL-3.0-only), without any warranty. The text is in /LICENSE. The pages for shared',
  'links and televisions have their own list in /web/licenses.txt.',
  'The server contains the following works by others.',
  ...[...texts].map(([text, names]) => `\n${line}\n${names.join('\n')}\n\n${text}`),
].join('\n')
writeFileSync(process.argv[2], `${output}\n`)
