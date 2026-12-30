// Writes the licences of everything that ends up in the published page.
import { execFileSync } from 'node:child_process'
import { existsSync, mkdirSync, readFileSync, readdirSync, writeFileSync } from 'node:fs'
import { dirname, join } from 'node:path'

const root = join(import.meta.dirname, '..')
const read = (folder) =>
  readdirSync(folder)
    .filter((name) => /^(licen[cs]e|copying|notice)/i.test(name) && !/apache/i.test(name))
    .map((name) => readFileSync(join(folder, name), 'utf8').trim())
    .join('\n\n')

/** Same text, many packages: every text appears once. */
const texts = new Map()
const add = (name, license, text) => {
  const key = text || `Licence: ${license}`
  texts.set(key, [...(texts.get(key) ?? []), `${name} (${license})`])
}

const { dependencies } = JSON.parse(readFileSync(join(root, 'package.json'), 'utf8'))
for (const name of Object.keys(dependencies)) {
  const folder = join(root, 'node_modules', name)
  const { version, license } = JSON.parse(readFileSync(join(folder, 'package.json'), 'utf8'))
  add(`${name} ${version}`, license, read(folder))
}

const metadata = JSON.parse(
  execFileSync(
    'cargo',
    ['metadata', '--format-version=1', '--locked', '--filter-platform=wasm32-unknown-unknown'],
    { cwd: join(root, '..'), encoding: 'utf8', maxBuffer: 1 << 28 },
  ),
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
visit(metadata.packages.find(({ name }) => name === 'photo-wasm').id)
const packages = metadata.packages.filter(({ id, source }) => source && wanted.has(id))
for (const { name, version, license, manifest_path: path } of packages) {
  add(`${name} ${version}`, license, read(dirname(path)))
}
add('Bricolage Grotesque', 'OFL-1.1', readFileSync(join(root, 'src/fonts/OFL.txt'), 'utf8').trim())

const line = '-'.repeat(72)
const output = [
  'This page is free software under the GNU Affero General Public License, version 3',
  '(AGPL-3.0-only), without any warranty: https://www.gnu.org/licenses/agpl-3.0.txt',
  'It contains the following works by others.',
  ...[...texts].map(([text, names]) => `${line}\n${names.join('\n')}\n\n${text}`),
].join('\n\n')
if (!existsSync(join(root, 'public'))) mkdirSync(join(root, 'public'))
writeFileSync(join(root, 'public/licenses.txt'), `${output}\n`)
