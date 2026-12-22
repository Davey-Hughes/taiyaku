#!/usr/bin/env node
// The names-and-paths check: finds names from the name list, home paths and tailnet hosts in what is
// about to be published. docs/superpowers/specs/2026-12-21-names-and-paths-check-design.md says why.
//
//   node scripts/check-names-and-paths.mjs [--base <rev>] [--fixed-only]   # this checkout and its branch's commits
//   node scripts/check-names-and-paths.mjs --pr <N> --base <rev>           # a pull request; needs FORGEJO_TOKEN
//   node scripts/check-names-and-paths.mjs --push <before> <after>         # the commits of a push
//   node scripts/check-names-and-paths.mjs --text <file> [--fixed-only]    # one file, such as a draft description
//   node --test scripts/check-names-and-paths.test.mjs
//
// The list is the text in NAME_LIST, or else the file that TAIYAKU_NAME_LIST points at. Exits 1
// with a hit and 2 when the check could not be done. Others read the output, so it says where a hit
// is and what kind it is, and never quotes it.
import { isUtf8 } from 'node:buffer'
import { spawnSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { lstatSync, readFileSync, readlinkSync } from 'node:fs'
import { parseArgs } from 'node:util'
import { digestLine, forgeRepository, ListError, parseList } from './name-list.mjs'
import { compile, findHits, keyOf } from './name-match.mjs'

class CheckError extends Error {}

// Any other error may quote a pattern or what was being read, so only its kind is told.
function problemOf(error) {
  if (error instanceof CheckError || error instanceof ListError) return error.message
  return String(error?.code ?? error?.name)
}

// --- git -----------------------------------------------------------------------

function runGit(args, input) {
  // A push sends an object itself, not the one that a replacement ref shows in its place here.
  // Git's own messages can quote a path or a revision, so they are dropped.
  const options = { input, maxBuffer: Infinity, stdio: ['pipe', 'pipe', 'ignore'] }
  return spawnSync('git', ['--no-replace-objects', ...args], options)
}

// A path need not be UTF-8, so git's output is held as one character for each byte.
const toBytes = (text) => Buffer.from(text, 'latin1')

function git(args, input) {
  const { status, stdout } = runGit(args, input)
  if (status !== 0) throw new CheckError(`git ${args[0]} failed`)
  return stdout.toString('latin1')
}

// The answer of a command that says no with status 1, which reads as null here.
function ask(...args) {
  const { status, stdout } = runGit(args)
  if (status === 1) return null
  if (status !== 0) throw new CheckError(`git ${args[0]} failed`)
  return stdout.toString('latin1').trim()
}

const commitOf = (rev) => ask('rev-parse', '--verify', '--quiet', `${rev}^{commit}`)
const isAncestor = (base, tip) => ask('merge-base', '--is-ancestor', base, tip) !== null

// Where the branch left its target, chosen and refused as resolveBase in check-comments.mjs does.
function findBase(given) {
  if (given === '') throw new CheckError('--base was given an empty revision')
  const target = given === undefined ? 'origin/main' : 'the revision given to --base'
  const tip = commitOf(given ?? 'origin/main')
  if (tip === null) {
    const hint = given === undefined ? '. Fetch it, or pass --base <rev>.' : ''
    throw new CheckError(`${target} is not a commit in this clone${hint}`)
  }
  const base = ask('merge-base', tip, 'HEAD')
  if (base === null) {
    throw new CheckError(
      `${target} and HEAD share no commit in this clone.` +
        ' A shallow clone must be fetched deep enough to reach their merge base.',
    )
  }
  return base
}

// Parents first, so that a file is reported by the commit that brought it in.
function commitsBetween(base, tip) {
  const listed = git(['rev-list', '--topo-order', '--reverse', '--parents', `${base}..${tip}`])
  return listed.split('\n').filter(Boolean).map((line) => {
    const [sha, ...parents] = line.split(' ')
    return { sha, parents: parents.length }
  })
}

// A submodule's object is a commit of another repository, so its path alone is searched.
const isBlob = (mode) => mode !== '160000'

// The files that each commit adds or changes, against each of its parents.
function changedFiles(commits) {
  const args = ['diff-tree', '--stdin', '--root', '-m', '-r', '-z', '--raw', '--no-abbrev', '--no-renames']
  const fields = git(args, commits.map(({ sha }) => `${sha}\n`).join('')).split('\0').values()
  const files = new Map(commits.map(({ sha }) => [sha, []]))
  let changed
  for (const field of fields) {
    if (field.startsWith(':')) {
      const [, mode, , oid, status] = field.split(' ')
      const { value: path } = fields.next()
      if (status !== 'D') changed.push({ path, oid, isBlob: isBlob(mode) })
    } else if (field) {
      changed = files.get(field.split(' ', 1)[0])
    }
  }
  return files
}

// The files in a listing by `ls-tree -r -z` or `ls-files -s -z`.
function listedFiles(listing) {
  return listing.split('\0').filter(Boolean).map((entry) => {
    const [, mode, oid, path] = /^(\d+) (?:blob |commit )?([0-9a-f]+)[^\t]*\t(.*)$/s.exec(entry)
    return { path, oid, isBlob: isBlob(mode) }
  })
}

// The content of each object, but for those that git cannot give.
function readObjects(oids) {
  const { stdout } = runGit(['cat-file', '--batch'], [...new Set(oids)].map((oid) => `${oid}\n`).join(''))
  const objects = new Map()
  for (let at = 0; at < stdout.length; ) {
    const end = stdout.indexOf('\n', at)
    // Git stopped inside a header, so no object follows.
    if (end < 0) break
    const start = end + 1
    const [oid, , size] = stdout.toString('latin1', at, start).split(' ')
    // "<oid> missing" has no size and nothing after it.
    at = start
    if (size === undefined) continue
    const data = stdout.subarray(start, start + Number(size))
    if (data.length === Number(size)) objects.set(oid, data)
    at += data.length + 1
  }
  return objects
}

// The name git gives a blob, by which a file on disk is known for one already read.
function blobId(data) {
  return createHash('sha1').update(`blob ${data.length}\0`).update(data).digest('hex')
}

// A symlink reads as the path it points at, which is what git keeps of it.
function readTracked(path) {
  const file = toBytes(path)
  try {
    const stat = lstatSync(file)
    if (stat.isSymbolicLink()) return readlinkSync(file, { encoding: 'buffer' })
    return stat.isFile() ? readFileSync(file) : null
  } catch (error) {
    if (error.code === 'ENOENT' || error.code === 'ENOTDIR') return null
    throw error
  }
}

// --- the report ------------------------------------------------------------------

const FIXED_RULES = { home: 'a home path whose user is not a placeholder', tailnet: 'a tailnet host name' }

// What can end a line, hide a part of it, pass for the rest of it, or be a command to the runner
// that prints it.
const UNSAFE = /[\p{Cc}\p{Cf}\p{Zl}\p{Zp}"\\]|[,:] |^(?:::|##\[)/u

function printable(path) {
  if (!UNSAFE.test(path)) return path
  const escaped = path
    .replace(/["\\]/g, '\\$&')
    .replace(/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/gu, (character) => `\\u{${character.codePointAt(0).toString(16)}}`)
  return `"${escaped}"`
}

class Report {
  commits = 0
  hits = 0
  // What is being read, to name if that fails.
  place = null
  #names
  #compiled
  #blobs = new Set()
  #paths = new Set()
  #pathHits = new Map()

  constructor(list) {
    this.#names = list.names
    this.#compiled = compile(list)
  }

  get counts() {
    return `${this.commits} commits, ${this.#blobs.size} files, ${this.#paths.size} paths: ${this.hits} hits`
  }

  #kindOf({ rule, name, matched }) {
    if (rule !== 'name') return FIXED_RULES[rule]
    const { find, category } = this.#names[name]
    const aliased = this.#names.filter((row) => row.alias)
    const written = aliased.find((row) => row.find === matched)
    // Rows that differ only in case or separators are one name, and not all of them have an alias.
    const row = written ?? aliased.find((row) => row.mode === 'loose' && keyOf(row.find) === keyOf(find))
    if (!row) return `a name from the name list's extras (${category})`
    const note = written ? '' : ' (match the case of the text)'
    return `a ${row.category} name from the name list; write its alias, ${row.alias}${note}`
  }

  #print(where, hit) {
    this.hits++
    console.log(`${where}: ${this.#kindOf(hit)}`)
  }

  #find(where, data) {
    this.place = where
    const hits = findHits(data, this.#compiled)
    this.place = null
    return hits
  }

  // Searches a text and tells the line of each hit.
  lines(where, data) {
    for (const hit of this.#find(where, data)) this.#print(`${where}, line ${hit.line}`, hit)
  }

  // Searches a text of one line.
  field(where, data) {
    for (const hit of this.#find(where, data)) this.#print(where, hit)
  }

  // What to call a file: its path, unless that would print a hit.
  nameOf({ path, oid }) {
    const hidden = `the file with object ${oid}`
    const text = toBytes(path).toString('utf8')
    if (!this.#pathHits.has(path)) {
      this.#pathHits.set(path, this.#find(`the path of ${hidden}`, Buffer.from(text)))
    }
    return this.#pathHits.get(path).length > 0 ? hidden : printable(text)
  }

  // Reports a path the first time it is met.
  path(prefix, file) {
    if (this.#paths.has(file.path)) return
    this.#paths.add(file.path)
    const name = this.nameOf(file)
    for (const hit of this.#pathHits.get(file.path)) this.#print(`${prefix}the path of ${name}`, hit)
  }

  hasRead(oid) {
    return this.#blobs.has(oid)
  }

  // Searches a blob the first time it is met. `read` gives its content.
  blob(where, oid, read) {
    if (this.#blobs.has(oid)) return
    this.#blobs.add(oid)
    this.lines(where, read())
  }
}

// --- what is searched --------------------------------------------------------------

function objectAt(report, place, objects, oid) {
  report.place = place
  const data = objects.get(oid)
  if (data === undefined) throw new CheckError('git cannot read it')
  return data
}

// Reads the files of one commit or tree together. Those of every commit at once could fill the
// memory with versions of one large file.
function searchFiles(report, prefix, files) {
  const blobs = files.filter((file) => file.isBlob).map(({ oid }) => oid)
  const objects = readObjects(blobs.filter((oid) => !report.hasRead(oid)))
  for (const file of files) {
    report.path(prefix, file)
    if (!file.isBlob) continue
    const where = `${prefix}${report.nameOf(file)}`
    report.blob(where, file.oid, () => objectAt(report, where, objects, file.oid))
  }
}

function searchCheckout(report) {
  for (const file of listedFiles(git(['ls-files', '-s', '-z']))) {
    if (!file.isBlob) {
      report.path('', file)
      continue
    }
    const name = report.nameOf(file)
    report.place = name
    const data = readTracked(file.path)
    if (data === null) continue
    report.path('', file)
    report.blob(name, blobId(data), () => data)
  }
}

function parseCommit(raw) {
  const end = raw.indexOf('\n\n')
  const header = raw.toString('latin1', 0, end).split('\n')
  const identity = (role) => {
    const line = header.find((line) => line.startsWith(`${role} `))
    return toBytes(line.slice(role.length + 1).replace(/ -?\d+ [+-]\d+$/, ''))
  }
  return {
    parents: header.filter((line) => line.startsWith('parent ')).length,
    author: identity('author'),
    committer: identity('committer'),
    message: raw.subarray(end + 2),
  }
}

function searchCommits(report, commits) {
  const changed = changedFiles(commits)
  const objects = readObjects(commits.map(({ sha }) => sha))
  for (const { sha, parents } of commits) {
    const name = `commit ${sha.slice(0, 9)}`
    const commit = parseCommit(objectAt(report, name, objects, sha))
    // What such a clone was cut off from would go unread, and the merge base does not show it: a
    // merged side can reach further back.
    if (commit.parents !== parents) throw new CheckError('this shallow clone lacks its parents. Fetch it deeper.')
    report.commits++
    report.lines(`${name}, message`, commit.message)
    report.field(`${name}, author`, commit.author)
    report.field(`${name}, committer`, commit.committer)
    searchFiles(report, `${name}, `, changed.get(sha))
  }
}

// Searches the commits, then the tree at a commit, or the checkout when none is given.
function searchHistory(report, commits, tip) {
  searchCommits(report, commits)
  if (tip) searchFiles(report, '', listedFiles(git(['ls-tree', '-r', '-z', tip])))
  else searchCheckout(report)
}

// As fetchPull in forge-commit-message.mjs asks for it, but an error there may quote the token.
async function fetchPull(number) {
  const token = process.env.FORGEJO_TOKEN
  if (!token) throw new CheckError('FORGEJO_TOKEN is not set')
  const { forge, repo } = forgeRepository()
  let res
  let pull
  try {
    res = await fetch(`${forge}/api/v1/repos/${repo}/pulls/${number}`, {
      headers: { Authorization: `token ${token}` },
      signal: AbortSignal.timeout(30_000),
    })
    if (res.ok) pull = await res.json()
  } catch {
    // Told below, as an answer of another shape is.
  }
  if (res && !res.ok) {
    // Left unread, a body that does not end would keep the process alive.
    await res.body?.cancel()
    throw new CheckError(`the forge did not give pull request ${number}: HTTP ${res.status}`)
  }
  if (typeof pull?.title !== 'string' || pull.body === undefined || typeof pull.head?.sha !== 'string') {
    throw new CheckError('the forge gave no usable answer: check its address, the token and the connection')
  }
  return pull
}

async function searchPull(report, number, base) {
  const { title, body, head } = await fetchPull(number)
  // Another commit, such as the target's own tip, could pass with little of the pull request read.
  if (commitOf('HEAD') !== head.sha) throw new CheckError("this clone's HEAD is not the head of the pull request")
  const commits = commitsBetween(findBase(base), 'HEAD')
  report.field('PR title', Buffer.from(title))
  report.lines('PR description', Buffer.from(body ?? ''))
  searchHistory(report, commits, 'HEAD')
}

function searchPush(report, before, after) {
  // Without the full history an ordinary push can look like a forced one.
  if (git(['rev-parse', '--is-shallow-repository']).trim() !== 'false') {
    throw new CheckError('this is a shallow clone, and a push needs the full history')
  }
  const tip = commitOf(after)
  if (tip === null) throw new CheckError('the pushed commit is not in this clone')
  const start = commitOf(before)
  if (start !== null && isAncestor(start, tip)) {
    searchHistory(report, commitsBetween(start, tip), tip)
  } else {
    console.log(`names and paths: a first or forced push, so only the tree at ${tip.slice(0, 9)} is read`)
    searchHistory(report, [], tip)
  }
}

function searchText(report, path) {
  let data
  try {
    data = readFileSync(path)
  } catch (error) {
    throw new CheckError(`cannot read the file given to --text: ${error.code}`)
  }
  const oid = blobId(data)
  report.blob(report.nameOf({ path: Buffer.from(path).toString('latin1'), oid }), oid, () => data)
}

// --- the command -------------------------------------------------------------------

const USAGE = `usage: check-names-and-paths.mjs [--base <rev>] [--fixed-only]
       check-names-and-paths.mjs --pr <N> --base <rev>
       check-names-and-paths.mjs --push <before> <after>
       check-names-and-paths.mjs --text <file> [--fixed-only]`

function readArguments() {
  const text = { type: 'string' }
  const flag = { type: 'boolean' }
  const options = { base: text, 'fixed-only': flag, pr: text, push: flag, text }
  let values
  let positionals
  try {
    ;({ values, positionals } = parseArgs({ options, allowPositionals: true }))
  } catch {
    throw new CheckError(USAGE)
  }
  const { base, pr, push, text: file, 'fixed-only': fixedOnly } = values
  const wellFormed =
    [pr, push, file].filter((mode) => mode !== undefined).length <= 1 &&
    positionals.length === (push ? 2 : 0) &&
    positionals.every(Boolean) &&
    (pr === undefined || (/^\d+$/.test(pr) && base !== undefined)) &&
    (base === undefined || (!push && file === undefined))
  if (!wellFormed) throw new CheckError(USAGE)
  if (fixedOnly && (pr || push)) {
    throw new CheckError('--fixed-only leaves the names unchecked, so --pr and --push do not take it')
  }
  return { base, pr, pushed: push && positionals, file, fixedOnly }
}

function readList() {
  const { NAME_LIST: text, TAIYAKU_NAME_LIST: path } = process.env
  if (text) return text
  if (text === '') throw new CheckError('NAME_LIST is empty: a run for a pull request from a fork gets no secret')
  if (!path) throw new CheckError('neither NAME_LIST nor TAIYAKU_NAME_LIST is set')
  let bytes
  try {
    bytes = readFileSync(path)
  } catch (error) {
    throw new CheckError(`cannot read the file TAIYAKU_NAME_LIST points at: ${error.code}`)
  }
  if (!isUtf8(bytes)) throw new CheckError('the file TAIYAKU_NAME_LIST points at is not UTF-8')
  return bytes.toString('utf8')
}

async function search(report, { base, pr, pushed, file }) {
  if (file !== undefined) return searchText(report, file)
  // From a directory inside the checkout, git would list the files there alone.
  process.chdir(toBytes(git(['rev-parse', '--show-toplevel']).slice(0, -1)).toString('utf8'))
  if (pr) await searchPull(report, pr, base)
  else if (pushed) searchPush(report, ...pushed)
  else searchHistory(report, commitsBetween(findBase(base), 'HEAD'))
}

async function main() {
  const options = readArguments()
  const text = options.fixedOnly ? null : readList()
  const report = new Report(text === null ? { names: [], allows: [] } : parseList(text))
  const checked = text === null ? 'fixed rules only' : digestLine(text)
  try {
    await search(report, options)
  } catch (error) {
    throw new CheckError((report.place ? `${report.place}: ` : '') + problemOf(error))
  }
  console.log(`names and paths: ${checked}; ${report.counts}`)
  return report.hits > 0 ? 1 : 0
}

// Left to Node, an error would exit 1, which here says that there is a hit.
try {
  process.exitCode = await main()
} catch (error) {
  console.error(`check-names-and-paths: ${problemOf(error)}`)
  process.exitCode = 2
}
