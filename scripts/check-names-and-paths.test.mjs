// Tests for scripts/check-names-and-paths.mjs, run as `node --test` (node's own runner, no install).
// The script runs as a subprocess in scratch repositories, with a stand-in forge on 127.0.0.1.
import assert from 'node:assert/strict'
import { execFile, execFileSync } from 'node:child_process'
import { randomBytes } from 'node:crypto'
import { appendFileSync, mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from 'node:fs'
import { createServer } from 'node:http'
import { tmpdir } from 'node:os'
import { dirname, join } from 'node:path'
import { after, before, beforeEach, describe, test } from 'node:test'
import { fileURLToPath } from 'node:url'
import { digestLine, formatList } from './name-list.mjs'

const SCRIPT = fileURLToPath(new URL('./check-names-and-paths.mjs', import.meta.url))
const TOKEN = 'test-token'

// Every name here is invented. A home path or a tailnet host is put together as the test runs, or
// this file would fail the check it tests.
const LIST = {
  names: [
    { find: 'Examplesite', mode: 'loose', category: 'site', alias: 'Qorvanelte' },
    { find: 'examplesite', mode: 'loose', category: 'site', alias: 'qorvanelte' },
    { find: 'Zorb', mode: 'loose', category: 'group', alias: 'Kelt' },
    { find: '203.0.113.7', mode: 'exact', category: 'address', alias: '' },
  ],
  allows: [{ find: 'Examplesite', pattern: 'examplesite theme', flags: 'i', reason: 'a CSS class' }],
}
const TEXT = formatList(LIST)
const HOME = '/home/' + 'bob'
const TAILNET = 'box.tail1234' + '.ts' + '.net'

const SITE = 'a site name from the name list; write its alias, Qorvanelte'
const GROUP = 'a group name from the name list; write its alias, Kelt'
const ADDRESS = "a name from the name list's extras (address)"
const HOME_PATH = 'a home path whose user is not a placeholder'
const TAILNET_HOST = 'a tailnet host name'
const ANY_CASE = ' (match the case of the text)'

// What no output may hold: a name, or anything else from a line with a hit. Each such line in a
// fixture has the word "beside" on it.
const UNSAYABLE = /example.?site|zorb|203\.0\.113|\bbob\b|tail1234|beside/i

// The gate and the CI runner set some of these, and a hook sets git's.
const SET_ELSEWHERE = /^(?:GIT_|FORGEJO_)|^(?:NAME_LIST|TAIYAKU_NAME_LIST|FORGE_URL)$/
const ENV = {
  ...Object.fromEntries(Object.entries(process.env).filter(([name]) => !SET_ELSEWHERE.test(name))),
  GIT_CONFIG_GLOBAL: '/dev/null',
  GIT_CONFIG_NOSYSTEM: '1',
}

let scratch
let server
let forge
let answer
let requests
let pullHead

// Answers with a pull request, at the head of the clone unless it says otherwise.
const gives = (pull) => {
  answer = (res) => {
    const json = JSON.stringify(pull && { head: { sha: pullHead }, ...pull })
    res.writeHead(200, { 'content-type': 'application/json' }).end(json)
  }
}

before(async () => {
  scratch = mkdtempSync(join(tmpdir(), 'check-names-and-paths-'))
  server = createServer((req, res) => {
    requests.push([req.method, req.url, req.headers.authorization])
    answer(res)
  })
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve))
  forge = `http://127.0.0.1:${server.address().port}`
})
after(() => {
  server.close()
  server.closeAllConnections()
  rmSync(scratch, { recursive: true, force: true })
})
beforeEach(() => {
  requests = []
  gives({ title: 'A change', body: '' })
})

// --- repositories ------------------------------------------------------------

let made = 0

function directory() {
  const dir = join(scratch, String(made++))
  mkdirSync(dir)
  return dir
}

function gitIn(env, dir, ...args) {
  const config = ['-c', 'user.name=t', '-c', 'user.email=t@localhost']
  return execFileSync('git', [...config, ...args], { cwd: dir, env: { ...ENV, ...env }, encoding: 'utf8' }).trim()
}
const git = (dir, ...args) => gitIn({}, dir, ...args)

function put(dir, path, content) {
  mkdirSync(dirname(join(dir, path)), { recursive: true })
  writeFileSync(join(dir, path), content)
}

const head = (dir) => git(dir, 'rev-parse', 'HEAD')
const objectOf = (dir, path) => git(dir, 'rev-parse', `HEAD:${path}`)
const at = (sha) => `commit ${sha.slice(0, 9)}`

function commit(dir, message = 'A change', ...options) {
  git(dir, 'add', '-A')
  git(dir, 'commit', '-q', '--allow-empty', '-m', message, ...options)
  return head(dir)
}

// A branch with nothing on it yet, whose base holds the files given.
function repository(files = { 'base.md': 'base\n' }) {
  const dir = directory()
  git(dir, 'init', '-q', '-b', 'main')
  for (const [path, content] of Object.entries(files)) put(dir, path, content)
  commit(dir, 'The base')
  git(dir, 'update-ref', 'refs/remotes/origin/main', 'HEAD')
  git(dir, 'switch', '-q', '-c', 'branch')
  return dir
}

function shallowClone(dir, depth) {
  const clone = directory()
  git(scratch, 'clone', '-q', '--depth', String(depth), '--no-single-branch', '-b', 'branch', `file://${dir}`, clone)
  return clone
}

function stored(dir, content) {
  const options = { cwd: dir, env: ENV, input: content, encoding: 'utf8' }
  return execFileSync('git', ['hash-object', '-w', '--stdin'], options).trim()
}

const storedAt = (dir, object) => join(dir, '.git/objects', object.slice(0, 2), object.slice(2))
const lose = (dir, object) => rmSync(storedAt(dir, object))

// Commits an entry whose path no file system need be able to hold.
function commitEntry(dir, mode, object, path) {
  const input = Buffer.concat([Buffer.from(`${mode} ${object}\t`), Buffer.from(path), Buffer.from('\0')])
  execFileSync('git', ['update-index', '-z', '--index-info'], { cwd: dir, env: ENV, input })
  git(dir, 'commit', '-q', '-m', 'A change')
  return head(dir)
}

// --- running -----------------------------------------------------------------

function run(dir, args = [], env = { NAME_LIST: TEXT }, timeout = 60_000) {
  const options = { cwd: dir, env: { ...ENV, ...env }, timeout, maxBuffer: 64 * 1024 * 1024 }
  return new Promise((resolve) => {
    execFile(process.execPath, [SCRIPT, ...args], options, (error, stdout, stderr) => {
      resolve({ code: error === null ? 0 : (error.code ?? error.signal), stdout, stderr })
    })
  })
}

const summary = (commits, files, paths, hits, checked = digestLine(TEXT)) =>
  `names and paths: ${checked}; ${commits} commits, ${files} files, ${paths} paths: ${hits} hits`

// A finished check: its lines above the last one, of which all are hits but the notes.
function reports({ code, stdout, stderr }, hits, last, notes = []) {
  assert.doesNotMatch(stdout, UNSAYABLE)
  assert.equal(stderr, '')
  assert.ok(stdout.endsWith('\n'))
  const lines = stdout.slice(0, -1).split('\n')
  const end = lines.pop()
  assert.deepEqual(lines, [...notes, ...hits])
  if (last) assert.equal(end, last)
  assert.match(end, new RegExp(`^names and paths: .* paths: ${hits.length} hits$`))
  assert.equal(code, hits.length > 0 ? 1 : 0)
}

// A check that could not be done, which must not read as a finished one.
function refuses({ code, stdout, stderr }, message) {
  assert.doesNotMatch(stdout + stderr, UNSAYABLE)
  assert.match(stderr, message)
  assert.doesNotMatch(stdout, /hits$/m)
  assert.equal(code, 2)
}

// --- the commits ---------------------------------------------------------------

describe('the commits of a branch', () => {
  test('a name in a file is reported by its commit and line', async () => {
    const dir = repository()
    put(dir, 'notes.md', 'first\nbeside Examplesite\n')
    const sha = commit(dir)
    reports(await run(dir), [`${at(sha)}, notes.md, line 2: ${SITE}`], summary(1, 2, 2, 1))
  })

  test('nothing is reported where there is nothing', async () => {
    const dir = repository()
    put(dir, 'notes.md', 'an Examplesite theme\n')
    commit(dir)
    reports(await run(dir), [], summary(1, 2, 2, 0))
  })

  test('a name that a later commit removes is still reported, by each version that held it', async () => {
    const dir = repository()
    put(dir, 'notes.md', 'beside Examplesite\n')
    const first = commit(dir)
    appendFileSync(join(dir, 'notes.md'), 'more\n')
    const second = commit(dir)
    put(dir, 'notes.md', 'clean\n')
    commit(dir)
    const hits = [first, second].map((sha) => `${at(sha)}, notes.md, line 1: ${SITE}`)
    reports(await run(dir), hits, summary(3, 4, 2, 2))
  })

  test('a file is reported by the commit that brought it in, whatever the dates say', async () => {
    const dir = repository()
    const dated = (year, ...args) => {
      git(dir, 'add', '-A')
      gitIn({ GIT_COMMITTER_DATE: `${year}-01-01T00:00:00Z` }, dir, ...args)
    }
    put(dir, 'notes.md', 'beside Zorb\n')
    dated(2020, 'commit', '-q', '-m', 'Add it')
    const first = head(dir)
    git(dir, 'switch', '-q', '-c', 'side')
    git(dir, 'mv', 'notes.md', 'moved.md')
    dated(2001, 'commit', '-q', '-m', 'Move it')
    git(dir, 'switch', '-q', 'branch')
    dated(2021, 'commit', '-q', '--allow-empty', '-m', 'Another')
    dated(2022, 'merge', '-q', '--no-ff', '-m', 'Merge', 'side')
    reports(await run(dir), [`${at(first)}, notes.md, line 1: ${GROUP}`], summary(4, 2, 3, 1))
  })

  test('a message is searched, by its line', async () => {
    const dir = repository()
    const sha = commit(dir, 'A subject\n\nfirst\nbeside Zorb')
    reports(await run(dir), [`${at(sha)}, message, line 4: ${GROUP}`], summary(1, 1, 1, 1))
  })

  test('an author and a committer are searched, names and emails', async () => {
    const dir = repository()
    const author = commit(dir, 'One', '--author', 'Beside <a@zorb>')
    gitIn({ GIT_COMMITTER_NAME: 'Beside Examplesite' }, dir, 'commit', '-q', '--allow-empty', '-m', 'Two')
    const committer = head(dir)
    reports(await run(dir), [`${at(author)}, author: ${GROUP}${ANY_CASE}`, `${at(committer)}, committer: ${SITE}`])
  })

  test('the date beside an author is not searched', async () => {
    const dir = repository()
    gitIn({ GIT_AUTHOR_DATE: '1234567890 +0000' }, dir, 'commit', '-q', '--allow-empty', '-m', 'A change')
    const number = { find: '1234567890', mode: 'loose', category: 'number', alias: '' }
    const list = formatList({ names: [number], allows: [] })
    reports(await run(dir, [], { NAME_LIST: list }), [], summary(1, 1, 1, 0, digestLine(list)))
  })

  test('a name in a path hides the path wherever the file is met', async () => {
    const dir = repository()
    put(dir, 'Examplesite.txt', 'beside Zorb\n')
    const first = commit(dir)
    const one = objectOf(dir, 'Examplesite.txt')
    put(dir, 'Examplesite.txt', 'beside 203.0.113.7\n')
    const second = commit(dir)
    const two = objectOf(dir, 'Examplesite.txt')
    put(dir, 'Examplesite.txt', `beside ${HOME}\n`)
    reports(await run(dir), [
      `${at(first)}, the path of the file with object ${one}: ${SITE}`,
      `${at(first)}, the file with object ${one}, line 1: ${GROUP}`,
      `${at(second)}, the file with object ${two}, line 1: ${ADDRESS}`,
      `the file with object ${two}, line 1: ${HOME_PATH}`,
    ], summary(2, 4, 2, 4))
  })

  test('a home path in a path hides it too', async () => {
    const dir = repository()
    const path = `agents/${HOME.replaceAll('/', '-')}-projects/notes.md`
    put(dir, path, 'text\n')
    const sha = commit(dir)
    const hidden = `the file with object ${objectOf(dir, path)}`
    reports(await run(dir, ['--fixed-only']), [`${at(sha)}, the path of ${hidden}: ${HOME_PATH}`])
  })

  test('a rename to a name is reported', async () => {
    const dir = repository()
    git(dir, 'mv', 'base.md', 'zorb.md')
    const sha = commit(dir)
    const hidden = `the file with object ${objectOf(dir, 'zorb.md')}`
    reports(await run(dir), [`${at(sha)}, the path of ${hidden}: ${GROUP}${ANY_CASE}`])
  })

  test('a file that the branch deletes is not read', async () => {
    const dir = repository({ 'base.md': 'base\n', 'gone.md': 'beside Examplesite\n', 'zorb.md': 'text\n' })
    git(dir, 'rm', '-q', 'gone.md', 'zorb.md')
    commit(dir)
    reports(await run(dir), [], summary(1, 1, 1, 0))
  })

  test('what a merge itself changes is read', async () => {
    const dir = repository()
    git(dir, 'switch', '-q', '-c', 'side')
    put(dir, 'side.md', 'side\n')
    commit(dir)
    git(dir, 'switch', '-q', 'branch')
    commit(dir)
    git(dir, 'merge', '-q', '--no-commit', 'side')
    put(dir, 'side.md', 'beside Zorb\n')
    const sha = commit(dir, 'Merge')
    put(dir, 'side.md', 'side\n')
    commit(dir)
    reports(await run(dir), [`${at(sha)}, side.md, line 1: ${GROUP}`], summary(4, 3, 2, 1))
  })

  test('a file that comes in by the second parent is read', async () => {
    const dir = repository()
    git(dir, 'switch', '-q', '--orphan', 'other')
    put(dir, 'other.md', 'beside Zorb\n')
    const other = commit(dir)
    git(dir, 'switch', '-q', 'branch')
    git(dir, 'merge', '-q', '--allow-unrelated-histories', '-m', 'Merge', 'other')
    reports(await run(dir), [`${at(other)}, other.md, line 1: ${GROUP}`], summary(2, 2, 2, 1))
  })

  test('a binary file is searched', async () => {
    const dir = repository()
    put(dir, 'cover.png', Buffer.concat([Buffer.from('89504e470d0a1a0a0000ff', 'hex'), Buffer.from(HOME)]))
    const sha = commit(dir)
    const last = summary(1, 2, 2, 1, 'fixed rules only')
    reports(await run(dir, ['--fixed-only']), [`${at(sha)}, cover.png, line 3: ${HOME_PATH}`], last)
  })

  test('a message that is not UTF-8 is searched', async () => {
    const dir = repository()
    const message = join(directory(), 'message')
    writeFileSync(message, Buffer.from('Caf\xe9\n\nbeside Zorb\n', 'latin1'))
    git(dir, '-c', 'i18n.commitEncoding=ISO-8859-1', 'commit', '-q', '--allow-empty', '-F', message)
    reports(await run(dir), [`${at(head(dir))}, message, line 3: ${GROUP}`])
  })

  test('a path that is not UTF-8 is searched, and its file is read', async () => {
    const dir = repository()
    const clean = objectOf(dir, 'base.md')
    const first = commitEntry(dir, '100644', clean, Buffer.from('caf\xe9 zo-rb.md', 'latin1'))
    const second = commitEntry(dir, '100644', stored(dir, 'beside Zorb\n'), Buffer.from('caf\xe9.md', 'latin1'))
    reports(await run(dir), [
      `${at(first)}, the path of the file with object ${clean}: ${GROUP}${ANY_CASE}`,
      `${at(second)}, caf\u{fffd}.md, line 1: ${GROUP}`,
    ])
  })

  // Its commit is in another repository, so this clone need not have it.
  const ELSEWHERE = 'a'.repeat(40)

  test('of a submodule only the path is read', async () => {
    const dir = repository()
    const sha = commitEntry(dir, '160000', ELSEWHERE, 'module')
    mkdirSync(join(dir, 'module'))
    reports(await run(dir), [], summary(1, 1, 2, 0))
    reports(await run(dir, ['--push', 'main', sha]), [], summary(1, 1, 2, 0))
  })

  test('a name in the path of a submodule is reported', async () => {
    const dir = repository()
    const start = head(dir)
    const sha = commitEntry(dir, '160000', ELSEWHERE, 'beside zorb')
    mkdirSync(join(dir, 'beside zorb'))
    const hit = `the path of the file with object ${ELSEWHERE}: ${GROUP}${ANY_CASE}`
    reports(await run(dir), [`${at(sha)}, ${hit}`], summary(1, 1, 2, 1))
    reports(await run(dir, ['--push', start, sha]), [`${at(sha)}, ${hit}`], summary(1, 1, 2, 1))
    // With no commit to read, only the tree or the checkout can show it.
    reports(await run(dir, ['--push', sha, sha]), [hit], summary(0, 1, 2, 1))
    reports(await run(dir, ['--base', 'HEAD']), [hit], summary(0, 1, 2, 1))
  })
})

describe('what a replacement ref hides', () => {
  // A push sends the object itself, whatever stands in for it in this clone.
  for (const kind of ['commit', 'blob']) {
    test(`is searched: a ${kind}`, async () => {
      const dir = repository()
      const start = head(dir)
      put(dir, 'notes.md', 'beside Zorb\n')
      const first = commit(dir)
      const blob = objectOf(dir, 'notes.md')
      put(dir, 'notes.md', 'clean\n')
      const tip = commit(dir)
      if (kind === 'blob') git(dir, 'replace', blob, stored(dir, 'clean\n'))
      else git(dir, 'replace', first, git(dir, 'commit-tree', '-p', start, '-m', 'Clean', `${start}^{tree}`))
      const hits = [`${at(first)}, notes.md, line 1: ${GROUP}`]
      reports(await run(dir), hits, summary(2, 3, 2, 1))
      reports(await run(dir, ['--push', start, tip]), hits, summary(2, 3, 2, 1))
    })
  }
})

// --- the checkout ----------------------------------------------------------------

describe('the files of a checkout', () => {
  test('a file is read as it stands on disk', async () => {
    const dir = repository({ 'base.md': 'beside Examplesite\n', 'fixed.md': 'beside Zorb\n' })
    put(dir, 'fixed.md', 'clean\n')
    reports(await run(dir), [`base.md, line 1: ${SITE}`], summary(0, 2, 2, 1))
  })

  test('a path from the base is searched', async () => {
    const dir = repository({ 'zorb.md': 'text\n' })
    const hidden = `the file with object ${objectOf(dir, 'zorb.md')}`
    reports(await run(dir), [`the path of ${hidden}: ${GROUP}${ANY_CASE}`], summary(0, 1, 1, 1))
  })

  test('a file that is gone or not tracked is skipped', async () => {
    const beside = 'beside Zorb\n'
    const dir = repository({ 'base.md': 'base\n', 'zorb.md': 'text\n', 'a/b.md': beside, 'c.md': beside })
    for (const path of ['zorb.md', 'a', 'c.md']) rmSync(join(dir, path), { recursive: true })
    put(dir, 'a', beside)
    put(dir, 'c.md/d.md', beside)
    reports(await run(dir), [], summary(0, 1, 1, 0))
  })

  test('a symlink is searched as the path it points at', async () => {
    const dir = repository()
    symlinkSync(`${HOME}/notes`, join(dir, 'link'))
    git(dir, 'add', 'link')
    const link = [`link, line 1: ${HOME_PATH}`]
    reports(await run(dir), link, summary(0, 2, 2, 1))
    const sha = commit(dir)
    reports(await run(dir), [`${at(sha)}, ${link}`], summary(1, 2, 2, 1))
  })

  test('the whole checkout is read from a directory inside it', async () => {
    const dir = repository({ 'base.md': 'beside Zorb\n', 'docs/a.md': 'text\n' })
    reports(await run(join(dir, 'docs')), [`base.md, line 1: ${GROUP}`], summary(0, 2, 2, 1))
  })

  test('every line arrives through a pipe', async () => {
    const dir = repository({ 'base.md': 'beside Zorb\n'.repeat(20_000) })
    const hits = Array.from({ length: 20_000 }, (_, index) => `base.md, line ${index + 1}: ${GROUP}`)
    reports(await run(dir), hits, summary(0, 1, 1, 20_000))
  })
})

describe('the base of a branch', () => {
  // One commit on the branch, and one that landed on main since.
  const forked = () => {
    const dir = repository()
    put(dir, 'own.md', 'beside Zorb\n')
    const own = commit(dir)
    git(dir, 'switch', '-q', 'main')
    commit(dir, 'beside Examplesite')
    git(dir, 'switch', '-q', 'branch')
    return { dir, hit: `${at(own)}, own.md, line 1: ${GROUP}` }
  }

  test('is where it left origin/main', async () => {
    const { dir, hit } = forked()
    git(dir, 'update-ref', 'refs/remotes/origin/main', 'main')
    reports(await run(dir), [hit], summary(1, 2, 2, 1))
  })

  test('is where it left the revision given', async () => {
    const { dir, hit } = forked()
    git(dir, 'update-ref', 'refs/remotes/origin/main', 'HEAD')
    reports(await run(dir, ['--base', 'main']), [hit], summary(1, 2, 2, 1))
  })

  test('must be found', async () => {
    const dir = repository()
    refuses(await run(dir, ['--base', '']), /--base was given an empty revision/)
    refuses(await run(dir, ['--base', 'zorb']), /the revision given to --base is not a commit in this clone/)
    git(dir, 'switch', '-q', '--orphan', 'other')
    commit(dir)
    refuses(await run(dir), /origin\/main and HEAD share no commit in this clone/)
    git(dir, 'update-ref', '-d', 'refs/remotes/origin/main')
    refuses(await run(dir), /origin\/main is not a commit in this clone\. Fetch it, or pass --base <rev>/)
  })
})

// --- a pull request ----------------------------------------------------------------

describe('a pull request', () => {
  const check = (dir, env = {}) => {
    pullHead = head(dir)
    const set = { NAME_LIST: TEXT, FORGE_URL: forge, FORGEJO_REPOSITORY: 'some/library', FORGEJO_TOKEN: TOKEN, ...env }
    // Shorter than the script's own limit on an answer, which would hide one that it waits for.
    return run(dir, ['--pr', '7', '--base', 'origin/main'], set, 20_000)
  }

  test('its title is searched, and it may have no description', async () => {
    gives({ title: 'Beside Zorb', body: null })
    reports(await check(repository()), [`PR title: ${GROUP}`], summary(0, 1, 1, 1))
    assert.deepEqual(requests, [['GET', '/api/v1/repos/some/library/pulls/7', `token ${TOKEN}`]])
  })

  test('its repository is the one the runner names', async () => {
    reports(await check(repository(), { FORGEJO_REPOSITORY: 'someone/else' }), [])
    assert.equal(requests[0][1], '/api/v1/repos/someone/else/pulls/7')
  })

  test('its description is searched, by its line', async () => {
    const body = 'Beside [this](https://e.test/Example%20site)\r\n\r\nplain&nbsp;```text```\r\nbeside Zorb'
    gives({ title: 'A change', body })
    const hits = [`PR description, line 1: ${SITE}${ANY_CASE}`, `PR description, line 4: ${GROUP}`]
    reports(await check(repository()), hits)
  })

  test('its commits and its tree are read, and not the checkout', async () => {
    const dir = repository({ 'base.md': 'beside Examplesite\n' })
    put(dir, 'notes.md', 'beside Zorb\n')
    const sha = commit(dir)
    put(dir, 'base.md', `beside ${HOME}\n`)
    const hits = [`${at(sha)}, notes.md, line 1: ${GROUP}`, `base.md, line 1: ${SITE}`]
    reports(await check(dir), hits, summary(1, 2, 2, 2))
  })

  test('a clone that reaches the merge base is deep enough', async () => {
    const dir = repository()
    put(dir, 'notes.md', 'beside Zorb\n')
    const sha = commit(dir)
    reports(await check(shallowClone(dir, 2)), [`${at(sha)}, notes.md, line 1: ${GROUP}`], summary(1, 2, 2, 1))
    refuses(await check(shallowClone(dir, 1)), /share no commit in this clone/)
  })

  test('a clone that reaches the merge base but not every commit is not', async () => {
    const dir = repository()
    git(dir, 'switch', '-q', '-c', 'side')
    commit(dir, 'beside Zorb')
    const cut = commit(dir, 'Two')
    commit(dir, 'Three')
    git(dir, 'switch', '-q', 'main')
    commit(dir, 'Landed')
    git(dir, 'switch', '-q', '-C', 'branch', 'main')
    commit(dir)
    git(dir, 'merge', '-q', '--no-ff', '-m', 'Merge', 'side')
    // Or the clone would reach as far back from its tip.
    git(dir, 'branch', '-q', '-D', 'side')
    const message = new RegExp(`^check-names-and-paths: ${at(cut)}: this shallow clone lacks its parents`)
    refuses(await check(shallowClone(dir, 3)), message)
  })

  test('must be the commit that the clone is at', async () => {
    const dir = repository()
    const older = head(dir)
    commit(dir)
    gives({ title: 'A change', body: '', head: { sha: older } })
    refuses(await check(dir), /^check-names-and-paths: this clone's HEAD is not the head of the pull request$/m)
  })

  test('that the forge never gives is not waited for', async () => {
    answer = () => {}
    const early = 'const { timeout } = AbortSignal; AbortSignal.timeout = (ms) => timeout.call(AbortSignal, ms / 100)'
    const preload = `--import="data:text/javascript,${encodeURIComponent(early)}"`
    refuses(await check(repository(), { NODE_OPTIONS: preload }), /the forge gave no usable answer/)
  })

  test('that cannot be read is an error', async () => {
    const dir = repository()
    refuses(await check(dir, { FORGEJO_TOKEN: '' }), /FORGEJO_TOKEN is not set/)
    refuses(await check(dir, { FORGE_URL: '' }), /no forge to ask: set FORGE_URL/)
    refuses(await check(dir, { FORGEJO_REPOSITORY: '' }), /no repository to ask about: set FORGEJO_REPOSITORY/)
    assert.deepEqual(requests, [])
    refuses(await check(dir, { FORGEJO_TOKEN: 'beside\nZorb' }), /the forge gave no usable answer/)
    refuses(await check(dir, { FORGE_URL: 'http://127.0.0.1:1' }), /the forge gave no usable answer/)
    // A body with no end.
    answer = (res) => res.writeHead(500).write('beside Zorb')
    refuses(await check(dir), /the forge did not give pull request 7: HTTP 500/)
    answer = (res) => res.writeHead(200).end('<p>beside Zorb</p>')
    refuses(await check(dir), /the forge gave no usable answer/)
    const whole = { title: 'A change', body: '' }
    const parts = [{ message: 'beside Zorb' }, { title: 'A change' }, { body: '' }]
    for (const pull of [null, ...parts, { ...whole, head: undefined }, { ...whole, head: {} }]) {
      gives(pull)
      refuses(await check(dir), /the forge gave no usable answer/)
    }
  })
})

test('a name in a path of the tree hides the path in a pull request and a push', async () => {
  const dir = repository({ 'zorb.md': 'beside Examplesite\n' })
  const sha = head(dir)
  const hidden = `the file with object ${objectOf(dir, 'zorb.md')}`
  const hits = [`the path of ${hidden}: ${GROUP}${ANY_CASE}`, `${hidden}, line 1: ${SITE}`]
  pullHead = sha
  const env = { NAME_LIST: TEXT, FORGE_URL: forge, FORGEJO_REPOSITORY: 'some/library', FORGEJO_TOKEN: TOKEN }
  reports(await run(dir, ['--pr', '7', '--base', 'main'], env), hits, summary(0, 1, 1, 2))
  reports(await run(dir, ['--push', sha, sha]), hits, summary(0, 1, 1, 2))
})

// --- a push ------------------------------------------------------------------------

describe('a push', () => {
  const treeOnly = (sha) => `names and paths: a first or forced push, so only the tree at ${sha.slice(0, 9)} is read`

  test('forward has its commits read, and the tree it leaves', async () => {
    const dir = repository({ 'base.md': 'beside Examplesite\n' })
    const start = head(dir)
    put(dir, 'notes.md', 'beside Zorb\n')
    const first = commit(dir)
    put(dir, 'notes.md', 'clean\n')
    const second = commit(dir)
    put(dir, 'later.md', 'beside Zorb\n')
    commit(dir, 'beside Zorb')
    const hits = [`${at(first)}, notes.md, line 1: ${GROUP}`, `base.md, line 1: ${SITE}`]
    reports(await run(dir, ['--push', start, second]), hits, summary(2, 3, 2, 2))
  })

  test('that is forced or the first has only its tree read', async () => {
    const dir = repository({ 'base.md': 'beside Examplesite\n' })
    const old = commit(dir, 'Old')
    git(dir, 'reset', '-q', '--hard', 'main')
    const tip = commit(dir, 'beside Zorb')
    for (const start of [old, '0'.repeat(40), 'a'.repeat(40)]) {
      const result = await run(dir, ['--push', start, tip])
      reports(result, [`base.md, line 1: ${SITE}`], summary(0, 1, 1, 1), [treeOnly(tip)])
    }
  })

  test('cannot be judged without the full history or its commit', async () => {
    const dir = repository()
    const start = head(dir)
    const tip = commit(dir)
    refuses(await run(shallowClone(dir, 1), ['--push', start, tip]), /shallow clone/)
    refuses(await run(dir, ['--push', start, 'a'.repeat(40)]), /the pushed commit is not in this clone/)
  })

  test('is not taken for a forced one when its history cannot be read', async () => {
    const dir = repository()
    const start = head(dir)
    const lost = commit(dir)
    const tip = commit(dir)
    lose(dir, lost)
    refuses(await run(dir, ['--push', start, tip]), /^check-names-and-paths: git merge-base failed$/m)
  })
})

// --- one file -----------------------------------------------------------------------

describe('one file', () => {
  test('is searched outside a repository too', async () => {
    const dir = directory()
    put(dir, 'draft.md', 'one\n\nbeside Examplesite\n')
    const result = await run(dir, ['--text', 'draft.md'], { NAME_LIST: TEXT, GIT_CEILING_DIRECTORIES: scratch })
    reports(result, [`draft.md, line 3: ${SITE}`], summary(0, 1, 0, 1))
  })

  test('is not named when its own path holds a name', async () => {
    const dir = repository({ 'zorb.md': 'beside Examplesite\n' })
    const hidden = `the file with object ${objectOf(dir, 'zorb.md')}`
    reports(await run(dir, ['--text', 'zorb.md']), [`${hidden}, line 1: ${SITE}`], summary(0, 1, 0, 1))
  })

  test('must be there', async () => {
    refuses(await run(directory(), ['--text', 'zorb.md']), /cannot read the file given to --text: ENOENT/)
  })
})

// --- the report -----------------------------------------------------------------------

describe('what a hit says', () => {
  const said = async (word, list = LIST) => {
    const dir = directory()
    put(dir, 'draft.md', `beside ${word}\n`)
    const { stdout } = await run(dir, ['--text', 'draft.md'], { NAME_LIST: formatList(list) })
    assert.doesNotMatch(stdout, UNSAYABLE)
    return stdout.split('\n').slice(0, -2).map((hit) => hit.replace('draft.md, line 1: ', ''))
  }

  for (const [word, what] of [
    ['Examplesite', SITE],
    ['examplesite', 'a site name from the name list; write its alias, qorvanelte'],
    ['EXAMPLESITE', SITE + ANY_CASE],
    ['Example site', SITE + ANY_CASE],
    ['Zorb', GROUP],
    ['203.0.113.7', ADDRESS],
    [HOME, HOME_PATH],
    [TAILNET, TAILNET_HOST],
  ]) {
    test(what, async () => assert.deepEqual(await said(word), [what]))
  }

  // A hit is known by the first row of its name, which here has no alias.
  test('a table name that an extra spells in another case keeps its alias', async () => {
    const extra = { find: 'EXAMPLESITE', mode: 'loose', category: 'service', alias: '' }
    const list = { names: [extra, ...LIST.names], allows: [] }
    assert.deepEqual(await said('EXAMPLESITE', list), [SITE + ANY_CASE])
    assert.deepEqual(await said('examplesite', list), [SITE.replace('Qor', 'qor')])
    // An exact row is a name of its own, so the line has two hits.
    list.names[0] = { ...extra, mode: 'exact' }
    assert.deepEqual(await said('EXAMPLESITE', list), [SITE + ANY_CASE, SITE + ANY_CASE])
  })

  test('an extra takes no alias from a name with other letters', async () => {
    const extra = { find: '\u{2605}', mode: 'exact', category: 'mark', alias: '' }
    const other = { find: '\u{2606}', mode: 'exact', category: 'mark', alias: 'dot' }
    const hits = await said('\u{2605}', { names: [other, extra], allows: [] })
    assert.deepEqual(hits, ["a name from the name list's extras (mark)"])
  })
})

describe('how a path is written', () => {
  for (const [path, written] of [
    ['a b/c.md', 'a b/c.md'],
    ['a\nb.md', '"a\\u{a}b.md"'],
    ['a\x1b[2Kb.md', '"a\\u{1b}[2Kb.md"'],
    ['a\x7f\u{85}b.md', '"a\\u{7f}\\u{85}b.md"'],
    ['a\u{2028}\u{202e}b.md', '"a\\u{2028}\\u{202e}b.md"'],
    ['a\\u{a}"b.md', '"a\\\\u{a}\\"b.md"'],
    // A runner takes a line that opens with one of these for a command.
    ['::add-mask::b.md', '"::add-mask::b.md"'],
    ['##[group]b.md', '"##[group]b.md"'],
    ['a.md, line 9: b.md', '"a.md, line 9: b.md"'],
  ]) {
    test(JSON.stringify(path), async () => {
      const dir = repository()
      const sha = commitEntry(dir, '100644', stored(dir, 'beside Zorb\n'), path)
      reports(await run(dir, ['--push', sha, sha]), [`${written}, line 1: ${GROUP}`])
    })
  }
})

// --- what stops the check ------------------------------------------------------------

describe('the name list', () => {
  test('may be a file', async () => {
    const dir = repository({ 'base.md': 'beside Zorb\n' })
    const path = join(directory(), 'list')
    writeFileSync(path, TEXT)
    reports(await run(dir, [], { TAIYAKU_NAME_LIST: path }), [`base.md, line 1: ${GROUP}`], summary(0, 1, 1, 1))
  })

  test('must be there and be a list', async () => {
    const dir = repository()
    const path = join(directory(), 'zorb')
    writeFileSync(path, TEXT)
    refuses(await run(dir, [], {}), /neither NAME_LIST nor TAIYAKU_NAME_LIST is set/)
    // As in a run for a pull request from a fork, which gets no secret.
    refuses(await run(dir, [], { NAME_LIST: '', TAIYAKU_NAME_LIST: path }), /NAME_LIST is empty/)
    const malformed = `${TEXT}name\tZorb\n`
    refuses(await run(dir, [], { NAME_LIST: malformed }), /name list, line 7: expected 5 fields, found 2/)
    const lost = { TAIYAKU_NAME_LIST: `${path}.md` }
    refuses(await run(dir, [], lost), /cannot read the file TAIYAKU_NAME_LIST points at: ENOENT/)
    writeFileSync(path, Buffer.from(`${TEXT}# \xe9\n`, 'latin1'))
    refuses(await run(dir, [], { TAIYAKU_NAME_LIST: path }), /the file TAIYAKU_NAME_LIST points at is not UTF-8/)
  })

  test('is not read when only the fixed rules are asked for', async () => {
    const dir = repository({ 'base.md': `beside Zorb\nbeside ${HOME}\nbeside ${TAILNET}\n` })
    const hits = [`base.md, line 2: ${HOME_PATH}`, `base.md, line 3: ${TAILNET_HOST}`]
    for (const env of [{}, { NAME_LIST: 'beside Zorb' }]) {
      reports(await run(dir, ['--fixed-only'], env), hits, summary(0, 1, 1, 2, 'fixed rules only'))
    }
  })
})

test('the last line counts what was read', async () => {
  const { stdout } = await run(repository())
  const list = 'name list: sha256 [0-9a-f]{12}, 3 names, 1 allowed patterns'
  assert.match(stdout, new RegExp(`^names and paths: ${list}; 0 commits, 1 files, 1 paths: 0 hits\n$`))
})

describe('arguments', () => {
  for (const args of [
    ['Examplesite'],
    ['--zorb'],
    ['--pr', '7'],
    ['--pr', 'zorb', '--base', 'main'],
    ['--pr', '7', '--base', 'main', '--text', 'base.md'],
    ['--push', 'main'],
    ['--push', '', 'main'],
    ['--push', 'main', 'main', 'main'],
    ['--push', 'main', 'main', '--base', 'main'],
    ['--push', 'main', 'main', '--text', 'base.md'],
    ['--text', 'base.md', '--base', 'main'],
  ]) {
    test(`are refused: ${args.map((arg) => arg || "''").join(' ')}`, async () => {
      refuses(await run(repository(), args), /^check-names-and-paths: usage: /)
    })
  }

  test('do not let a pull request or a push go without the names', async () => {
    const dir = repository()
    for (const mode of [['--pr', '7', '--base', 'main'], ['--push', 'main', 'main']]) {
      refuses(await run(dir, ['--fixed-only', ...mode]), /--fixed-only leaves the names unchecked/)
    }
  })
})

describe('an unexpected failure', () => {
  // The name's pattern runs out of stack on a gap this long.
  const TOO_LONG = `beside E${' '.repeat(16_000_000)}xamplesite`

  test('in a search names the place alone', async () => {
    const dir = repository()
    put(dir, 'zorb.md', TOO_LONG)
    const sha = commit(dir)
    const hidden = `the file with object ${objectOf(dir, 'zorb.md')}`
    const result = await run(dir)
    refuses(result, /./)
    assert.equal(result.stderr, `check-names-and-paths: ${at(sha)}, ${hidden}: RangeError\n`)
  })

  test('in a message names its commit', async () => {
    const dir = repository()
    const message = join(directory(), 'message')
    writeFileSync(message, TOO_LONG)
    git(dir, 'commit', '-q', '--allow-empty', '-F', message)
    refuses(await run(dir), new RegExp(`^check-names-and-paths: ${at(head(dir))}, message: RangeError$`, 'm'))
  })

  test('to read an object names the place', async () => {
    const dir = repository()
    put(dir, 'notes.md', `beside Zorb${randomBytes(10_000).toString('hex')}\n`)
    const message = new RegExp(`^check-names-and-paths: ${at(commit(dir))}, notes\\.md: git cannot read it$`, 'm')
    const object = objectOf(dir, 'notes.md')
    const half = readFileSync(storedAt(dir, object)).subarray(0, 5_000)
    lose(dir, object)
    refuses(await run(dir), message)
    // Git still gives the size of one that is cut short.
    writeFileSync(storedAt(dir, object), half)
    refuses(await run(dir), message)
  })

  // Runs the check with a shell script in git's place, which has the real one as $real.
  function runWithGit(dir, script) {
    const real = execFileSync('sh', ['-c', 'command -v git'], { env: ENV, encoding: 'utf8' }).trim()
    const bin = directory()
    writeFileSync(join(bin, 'git'), `#!/bin/sh\nreal='${real}'\n${script}\n`, { mode: 0o755 })
    return run(dir, [], { NAME_LIST: TEXT, PATH: `${bin}:${process.env.PATH}` }, 20_000)
  }

  test('of git inside an answer names the place', async () => {
    const dir = repository()
    const sha = commit(dir)
    // Cuts the answer in the header of its first object.
    const cut = 'case " $* " in *" cat-file "*) "$real" "$@" | head -c 20 ;; *) exec "$real" "$@" ;; esac'
    const message = new RegExp(`^check-names-and-paths: ${at(sha)}: git cannot read it$`, 'm')
    refuses(await runWithGit(dir, cut), message)
  })

  test('that git tells of in its own words is told without them', async () => {
    const dir = repository()
    commit(dir)
    const telling = 'echo "fatal: beside Zorb" >&2'
    reports(await runWithGit(dir, `${telling}; exec "$real" "$@"`), [], summary(1, 1, 1, 0))
    const failed = await runWithGit(dir, `${telling}; exit 128`)
    refuses(failed, /./)
    assert.equal(failed.stderr, 'check-names-and-paths: git rev-parse failed\n')
  })

  test('to read a file names the place', async () => {
    const dir = repository()
    const path = 'a'.repeat(300)
    commitEntry(dir, '100644', objectOf(dir, 'base.md'), path)
    refuses(await run(dir), new RegExp(`^check-names-and-paths: ${path}: ENAMETOOLONG$`, 'm'))
  })

  test('of git stops the check', async () => {
    const outside = { NAME_LIST: TEXT, GIT_CEILING_DIRECTORIES: scratch }
    refuses(await run(directory(), [], outside), /git rev-parse failed/)
    refuses(await run(repository(), [], { NAME_LIST: TEXT, PATH: scratch }), /git rev-parse failed/)
  })
})
