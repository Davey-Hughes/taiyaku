// Tests for scripts/release-tags.sh and for what .github/workflows/release.yml shares with the forge's
// image job, run as `node --test` (node's own runner, no install).
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { join } from 'node:path'
import { describe, test } from 'node:test'
import { fileURLToPath } from 'node:url'

const ROOT = fileURLToPath(new URL('..', import.meta.url))
const SCRIPT = join(ROOT, 'scripts/release-tags.sh')

const run = (tag, tags = [tag]) =>
  spawnSync('sh', [SCRIPT, tag], { input: tags.map((other) => `${other}\n`).join(''), encoding: 'utf8' })

describe('the image tags of a release', () => {
  for (const [what, tag, others, want] of [
    ['the first release takes every tag', 'v1.0.0', [], ['1.0.0', '1.0', 'latest']],
    ['the newest release takes every tag', 'v1.2.3', ['v1.2.2', 'v1.1.9', 'v0.9.0'], ['1.2.3', '1.2', 'latest']],
    ['a patch of an older series leaves latest alone', 'v1.1.5', ['v1.1.4', 'v1.2.0'], ['1.1.5', '1.1']],
    ['an old release built again moves nothing', 'v1.1.4', ['v1.1.5', 'v1.2.0'], ['1.1.4']],
    ['numbers are compared as numbers', 'v1.10.0', ['v1.9.0', 'v1.2.11'], ['1.10.0', '1.10', 'latest']],
    ['patches are compared as numbers', 'v1.2.9', ['v1.2.10'], ['1.2.9']],
    ['a pre-release takes its own tag alone', 'v1.0.0-rc1', [], ['1.0.0-rc1']],
    ['a pre-release of a newer version holds nothing back', 'v1.2.3', ['v2.0.0-rc1', 'v1.2.4-rc.1'], ['1.2.3', '1.2', 'latest']],
    ['a tag that is no version holds nothing back', 'v1.2.3', ['vNext', 'v9', 'v9.9'], ['1.2.3', '1.2', 'latest']],
  ]) {
    test(what, () => {
      for (const tags of [[tag, ...others], [...others, tag]]) {
        const { status, stdout, stderr } = run(tag, tags)
        assert.equal(status, 0, stderr)
        assert.deepEqual(stdout.trimEnd().split('\n'), want)
      }
    })
  }

  for (const tag of ['', 'v1', 'v1.2', '1.2.3', 'v1.2.3.4', 'vNext', 'v01.2.3', 'v1.2.3-', 'v1.2.3+build', 'v1.2.3 latest', 'v1.2.3\nlatest']) {
    test(`${JSON.stringify(tag)} is refused`, () => {
      const { status, stdout, stderr } = run(tag)
      assert.equal(status, 1)
      assert.equal(stdout, '')
      assert.match(stderr, /is not a release tag/)
    })
  }
})

describe('the release workflow', () => {
  const workflow = (path) => readFileSync(join(ROOT, path), 'utf8')
  const step = (text, name) => new RegExp(`- name: ${name}\\n[^]*?run: \\|\\n((?: {10}.*\\n)+)`).exec(text)?.[1]
  const release = workflow('.github/workflows/release.yml')

  test("probes its image as the forge's image job does", () => {
    const name = 'Run it until it is healthy, and probe it'
    const probe = step(workflow('.forgejo/workflows/ci.yml'), name)
    assert.match(probe, /taiyaku-probe/)
    assert.equal(step(release, name), probe)
  })

  test('pushes only once the probe has passed', () => {
    const steps = release.split(/^ {6}- name: /m).slice(1)
    const first = (command) => steps.findIndex((text) => text.includes(command))
    assert.ok(first('taiyaku-probe') >= 0)
    assert.ok(first('docker push') > first('taiyaku-probe'))
  })

  // An action's tag can be moved to other code, which would run with the token that pushes the image.
  test('uses no action', () => assert.doesNotMatch(release, /^\s*(- )?uses:/m))
})
