import { execFile, spawn } from 'node:child_process'
import { once } from 'node:events'
import { mkdtemp, rm, writeFile } from 'node:fs/promises'
import { createServer } from 'node:net'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'
import { promisify } from 'node:util'
import assert from 'node:assert/strict'

const runFile = promisify(execFile)

test('headless mode lifecycle, readiness, and concurrent start', { timeout: 30_000 }, async () => {
  const directory = await mkdtemp(join(tmpdir(), 'mode-runner-cli-'))
  const config = join(directory, 'config.yaml')
  const call = (...args) => runFile(process.env.MODE_RUNNER_TEST_CLI, ['--config', config, ...args])
  const json = async (...args) => {
    const { stdout, stderr } = await call(...args, '--json')
    assert.equal(stderr, '')
    const result = JSON.parse(stdout)
    assert.equal(result.version, 1)
    return result
  }

  let external
  try {
    const reservation = createServer()
    await new Promise((resolve, reject) => {
      reservation.once('error', reject)
      reservation.listen(0, '127.0.0.1', resolve)
    })
    const { port } = reservation.address()
    await new Promise((resolve, reject) => reservation.close(error => error ? reject(error) : resolve()))

    await writeFile(join(directory, 'server.cjs'), `
      const http = require('node:http')
      const fs = require('node:fs')
      http.createServer((request, response) => {
        response.writeHead(fs.existsSync('ready') ? 204 : 503)
        response.end()
      }).listen(${port}, '127.0.0.1', () => {
        console.log('first line')
        console.log('last line')
      })
    `)
    await writeFile(config, `
tabs:
  - id: event-search
    title: Event Search
    buttons:
      - id: mock
        title: Mock
        on_deactivate: {sigint: true, sigkill: true, timeout: 0.1s}
        scripts:
          - id: server
            title: Server
            executable: ${JSON.stringify(process.execPath)}
            arguments: [server.cjs]
            cwd: .
            ready_url: http://127.0.0.1:${port}/health
      - id: menu
        title: Menu
        source: {type: package_scripts}
`)
    const list = await json('list')
    assert.deepEqual(list.projects.map(project => [project.id, project.modes.map(mode => mode.id)]),
      [['event-search', ['mock']]])
    await assert.rejects(call('status', 'missing', '--json'), error => {
      assert.equal(error.code, 3)
      assert.equal(error.stdout, '')
      assert.match(error.stderr, /Unknown project/)
      return true
    })
    const start = () => json('start', 'event-search', 'mock')
    const starts = await Promise.all([start(), start(), start()])
    const pid = starts[0].processes[0].pid
    assert.ok(pid > 0)
    assert.deepEqual(starts.map(result => result.processes[0].pid), [pid, pid, pid])

    const pending = await json('status', 'event-search')
    assert.equal(pending.processes[0].pid, pid)
    assert.equal(pending.processes[0].processState, 'running')
    assert.equal(pending.processes[0].readiness, 'pending')
    await assert.rejects(call('start', 'event-search', 'mock', '--wait', '--timeout', '0.5', '--json'), error => {
      assert.equal(error.code, 5)
      assert.equal(error.stdout, '')
      assert.match(error.stderr, /Timed out/)
      return true
    })

    await writeFile(join(directory, 'ready'), '')
    const ready = await json('start', 'event-search', 'mock', '--wait')
    assert.equal(ready.processes[0].pid, pid)
    assert.equal(ready.processes[0].readiness, 'ready')
    const logs = await json('logs', 'event-search', '--tail', '1')
    assert.equal(logs.logs[0].text, 'last line')
    assert.match((await call('logs', 'event-search', '--tail', '1')).stdout, /last line/)

    const restarted = await json('restart', 'event-search', 'mock', '--wait')
    assert.notEqual(restarted.processes[0].pid, pid)
    assert.equal(restarted.processes[0].readiness, 'ready')
    const stopped = await json('stop', 'event-search')
    assert.deepEqual(stopped.activeModeIDs, [])
    assert.deepEqual((await json('stop', 'event-search')).activeModeIDs, [])
    assert.equal((await json('logs', 'event-search', '--tail', '1')).logs[0].text, 'last line')

    external = spawn(process.execPath, ['server.cjs'], { cwd: directory })
    await once(external.stdout, 'data')
    const adopted = await json('start', 'event-search', 'mock', '--wait')
    assert.equal(adopted.processes[0].pid, external.pid)
    assert.equal(adopted.processes[0].origin, 'adopted')
    assert.equal((await json('logs', 'event-search')).logs[0].captured, false)
    const externalExit = once(external, 'exit')
    await json('stop', 'event-search')
    await externalExit
  } finally {
    await call('stop', 'event-search').catch(() => {})
    external?.kill('SIGKILL')
    await rm(directory, { recursive: true, force: true })
  }
})
