import { beforeEach, describe, expect, it, vi } from 'vitest'

const ipc = vi.hoisted(() => ({
  janStatus: vi.fn(),
  installJan: vi.fn(),
  configureJan: vi.fn(),
  launchJan: vi.fn(),
  smokeTest: vi.fn(),
  onBackendLog: vi.fn(),
  onPortalLogin: vi.fn(),
  portalStartLogin: vi.fn(),
  portalGetForm: vi.fn(),
  portalCreateKey: vi.fn(),
  portalListKeys: vi.fn(),
  portalUseKey: vi.fn(),
  portalClose: vi.fn(),
}))

const secrets = vi.hoisted(() => ({ registerSecret: vi.fn() }))

vi.mock('./ipc', () => ipc)
vi.mock('./trace', () => secrets)

import type { FlowResults, StepId } from './flow'
import type { StepRun } from './orchestrator'
import { createRunners, type KeyAnswer, type KeyPrompt, type RunnerBridge } from './runners'

const TOKEN = 'rcp-token-0123456789'
const SETTINGS_PATH = '~/.local/share/Jan/data/settings.json'

const asker = (answer: KeyAnswer | ((prompt: KeyPrompt) => Promise<KeyAnswer>) = {}) =>
  vi.fn<(prompt: KeyPrompt) => Promise<KeyAnswer>>(async (prompt) =>
    typeof answer === 'function' ? answer(prompt) : answer,
  )

const bridge = (over: Partial<RunnerBridge> = {}): RunnerBridge => ({
  results: () => ({}),
  channel: () => 'stable',
  askKeys: vi.fn(async () => ({})),
  ...over,
})

const withKey = (): FlowResults => ({ rcpKey: { status: 'passed', token: TOKEN, keyName: 'DesktopAI' } })

const runners = (over: Partial<RunnerBridge> = {}): StepRun[] => createRunners(bridge(over))

const step = (list: StepRun[], id: StepId): StepRun => {
  const found = list.find((entry) => entry.id === id)
  if (!found) throw new Error(`no runner for ${id}`)
  return found
}

const run = async (list: StepRun[], id: StepId) => {
  const lines: string[] = []
  const outcome = await step(list, id).run({ emit: (line) => lines.push(line) })
  return { outcome, lines }
}

const noBackendLog = () => ipc.onBackendLog.mockResolvedValue(() => {})
const noPortalEvent = () => ipc.onPortalLogin.mockResolvedValue(() => {})

beforeEach(() => {
  vi.clearAllMocks()
  noBackendLog()
  noPortalEvent()
  ipc.configureJan.mockResolvedValue({
    settingsPath: SETTINGS_PATH,
    created: false,
    changed: true,
    backup: `${SETTINGS_PATH}.bak`,
    selectedModelSet: true,
  })
  ipc.janStatus.mockResolvedValue({ installed: true, version: '0.7.0', path: '/opt/Jan' })
  ipc.launchJan.mockResolvedValue(undefined)
  ipc.smokeTest.mockResolvedValue({ ok: true, detail: 'pong', error: null })
  ipc.portalClose.mockResolvedValue(undefined)
  ipc.portalListKeys.mockResolvedValue([])
})

describe('runner order', () => {
  it('runs the RCP key before the Jan step', () => {
    expect(runners().map((entry) => entry.id)).toEqual(['network', 'rcpKey', 'jan'])
  })
})

describe('network runner', () => {
  it('passes when the portal answers', async () => {
    const fetchMock = vi.fn().mockResolvedValue({})
    vi.stubGlobal('fetch', fetchMock)

    const { outcome, lines } = await run(runners(), 'network')

    expect(outcome.status).toBe('passed')
    expect(fetchMock).toHaveBeenCalledWith(
      'https://portal.rcp.epfl.ch',
      expect.objectContaining({ mode: 'no-cors' }),
    )
    expect(lines.join('\n')).toContain('reachable')
    vi.unstubAllGlobals()
  })

  it('fails with the network error kind when the fetch throws', async () => {
    vi.stubGlobal('fetch', vi.fn().mockRejectedValue(new Error('offline')))

    const { outcome, lines } = await run(runners(), 'network')

    expect(outcome).toEqual({ status: 'failed', error: { kind: 'network', message: expect.any(String) } })
    expect(lines.join('\n')).toContain('not reachable')
    vi.unstubAllGlobals()
  })
})

describe('jan runner', () => {
  it('configures an existing install, smokes the key and starts Jan', async () => {
    const { outcome, lines } = await run(runners({ results: withKey }), 'jan')

    expect(ipc.installJan).not.toHaveBeenCalled()
    expect(ipc.configureJan).toHaveBeenCalledWith('stable', TOKEN, false)
    expect(ipc.smokeTest).toHaveBeenCalledWith(TOKEN)
    expect(ipc.launchJan).toHaveBeenCalledWith('stable')
    expect(outcome).toEqual({
      status: 'passed',
      result: { version: '0.7.0', path: '/opt/Jan', configPath: SETTINGS_PATH, ok: true, detail: 'pong' },
    })
    const text = lines.join('\n')
    expect(text).toContain('already installed')
    expect(text).toContain(`The RCP provider is written to ${SETTINGS_PATH}`)
    expect(text).toContain(`The previous settings are kept in ${SETTINGS_PATH}.bak`)
    expect(text).toContain('The default model is set to RCP epfl-aiaas/large')
    expect(text).toContain('The smoke test passed')
    expect(text).not.toContain(TOKEN)
  })

  it('installs the chosen channel and configures it as a fresh install', async () => {
    ipc.janStatus.mockResolvedValue({ installed: false, version: null, path: null })
    ipc.installJan.mockResolvedValue({ version: '0.7.1', path: '/opt/Jan-nightly' })

    const { outcome, lines } = await run(runners({ results: withKey, channel: () => 'nightly' }), 'jan')

    expect(ipc.janStatus).toHaveBeenCalledWith('nightly')
    expect(ipc.installJan).toHaveBeenCalledWith('nightly')
    expect(ipc.configureJan).toHaveBeenCalledWith('nightly', TOKEN, true)
    expect(outcome).toMatchObject({ status: 'passed', result: { version: '0.7.1', path: '/opt/Jan-nightly' } })
    expect(lines.join('\n')).toContain('Jan 0.7.1 is installed')
  })

  it('asks to quit Jan and keeps the fresh install on retry', async () => {
    ipc.janStatus.mockResolvedValueOnce({ installed: false, version: null, path: null })
    ipc.installJan.mockResolvedValue({ version: '0.7.1', path: '/opt/Jan' })
    ipc.configureJan.mockRejectedValueOnce({ kind: 'jan-running', message: 'Jan is running' })
    const list = runners({ results: withKey })

    const first = await run(list, 'jan')

    expect(first.outcome).toEqual({ status: 'failed', error: { kind: 'jan-running', message: 'Jan is running' } })
    expect(first.lines.join('\n')).toContain('Quit Jan, then retry')
    expect(ipc.smokeTest).not.toHaveBeenCalled()

    const second = await run(list, 'jan')

    expect(second.outcome.status).toBe('passed')
    expect(ipc.installJan).toHaveBeenCalledTimes(1)
    expect(ipc.configureJan).toHaveBeenLastCalledWith('stable', TOKEN, true)
  })

  it('asks for one start of Jan when its settings do not exist yet', async () => {
    ipc.configureJan.mockRejectedValue({ kind: 'jan-needs-first-run', message: 'start Jan once' })

    const { outcome, lines } = await run(runners({ results: withKey }), 'jan')

    expect(outcome).toEqual({ status: 'failed', error: { kind: 'jan-needs-first-run', message: 'start Jan once' } })
    expect(lines.join('\n')).toContain('Start Jan once, quit it, then retry')
  })

  it('fails the step when the configuration fails', async () => {
    ipc.configureJan.mockRejectedValue({ kind: 'io', message: 'disk full' })

    const { outcome, lines } = await run(runners({ results: withKey }), 'jan')

    expect(outcome).toEqual({ status: 'failed', error: { kind: 'io', message: 'disk full' } })
    expect(ipc.smokeTest).not.toHaveBeenCalled()
    expect(lines.join('\n')).toContain('The Jan configuration failed')
  })

  it('fails with the smoke error kind and does not start Jan', async () => {
    ipc.smokeTest.mockResolvedValue({ ok: false, detail: null, error: 'HTTP 401' })

    const { outcome, lines } = await run(runners({ results: withKey }), 'jan')

    expect(outcome).toEqual({ status: 'failed', error: { kind: 'smoke', message: 'HTTP 401' } })
    expect(ipc.launchJan).not.toHaveBeenCalled()
    expect(lines.join('\n')).toContain('The smoke test failed: HTTP 401')
  })

  it('warns when Jan does not start after a complete configuration', async () => {
    ipc.launchJan.mockRejectedValue({ kind: 'launch', message: 'no display' })

    const { outcome, lines } = await run(runners({ results: withKey }), 'jan')

    expect(outcome).toMatchObject({ status: 'warning', result: { detail: 'no display', configPath: SETTINGS_PATH } })
    expect(lines.join('\n')).toContain('Jan did not start: no display')
  })

  it('fails without a key from the previous step', async () => {
    const { outcome, lines } = await run(runners(), 'jan')

    expect(outcome).toEqual({
      status: 'failed',
      error: { kind: 'missing-key', message: expect.any(String) },
    })
    expect(ipc.configureJan).not.toHaveBeenCalled()
    expect(lines.join('\n')).toContain('No RCP key is available')
  })

  it('fails with the backend error kind when the status call fails', async () => {
    ipc.janStatus.mockRejectedValue({ kind: 'install', message: 'boom' })

    const { outcome } = await run(runners(), 'jan')

    expect(outcome).toEqual({ status: 'failed', error: { kind: 'install', message: 'boom' } })
  })
})

describe('rcpKey runner', () => {
  const loginOk = (form: { units: string[]; existingKey: boolean }) => {
    ipc.portalStartLogin.mockImplementation(async () => {
      const handler = ipc.onPortalLogin.mock.calls[0][0]
      handler({ ok: true, error: null })
    })
    ipc.portalGetForm.mockResolvedValue(form)
  }

  it('creates a key without a pause when one unit is offered', async () => {
    loginOk({ units: ['ENAC'], existingKey: false })
    ipc.portalCreateKey.mockResolvedValue({ name: 'DesktopAI', token: TOKEN })
    const askKeys = asker()

    const { outcome, lines } = await run(runners({ askKeys }), 'rcpKey')

    expect(askKeys).not.toHaveBeenCalled()
    expect(ipc.portalCreateKey).toHaveBeenCalledWith('DesktopAI', 'ENAC')
    expect(outcome).toEqual({
      status: 'passed',
      result: { keyName: 'DesktopAI', token: TOKEN },
    })
    expect(secrets.registerSecret).toHaveBeenCalledWith(TOKEN)
    expect(lines.join('\n')).not.toContain(TOKEN)
  })

  it('pauses on the unit picker and creates the key with the chosen unit', async () => {
    loginOk({ units: ['ENAC', 'STI'], existingKey: false })
    ipc.portalCreateKey.mockResolvedValue({ name: 'MyKey', token: TOKEN })
    const askKeys = asker({ unit: 'STI', keyName: 'MyKey' })

    const { outcome } = await run(runners({ askKeys }), 'rcpKey')

    const prompt = askKeys.mock.calls[0][0]
    expect(prompt.showUnitPicker).toBe(true)
    expect(prompt.branch).toBe('fresh')
    expect(prompt.units).toEqual(['ENAC', 'STI'])
    expect(ipc.portalCreateKey).toHaveBeenCalledWith('MyKey', 'STI')
    expect(outcome.status).toBe('passed')
  })

  it('reuses an existing key without prompting', async () => {
    loginOk({ units: ['ENAC'], existingKey: true })
    ipc.portalCreateKey.mockResolvedValue({ name: 'DesktopAI', token: TOKEN })
    const askKeys = asker()

    const { outcome, lines } = await run(runners({ askKeys }), 'rcpKey')

    expect(askKeys).not.toHaveBeenCalled()
    expect(ipc.portalCreateKey).toHaveBeenCalledWith('DesktopAI', 'ENAC')
    expect(outcome).toEqual({
      status: 'passed',
      result: { keyName: 'DesktopAI', token: TOKEN },
    })
    expect(secrets.registerSecret).toHaveBeenCalledWith(TOKEN)
    expect(lines.join('\n')).not.toContain(TOKEN)
  })

  it('waits for the answer before it continues', async () => {
    loginOk({ units: ['ENAC', 'STI'], existingKey: false })
    let answer: (value: KeyAnswer) => void = () => {}
    const askKeys = vi.fn<(prompt: KeyPrompt) => Promise<KeyAnswer>>(
      () =>
        new Promise<KeyAnswer>((resolve) => {
          answer = resolve
        }),
    )

    const pending = run(runners({ askKeys }), 'rcpKey')
    let settled = false
    void pending.then(() => {
      settled = true
    })
    await new Promise((resolve) => setTimeout(resolve, 5))
    expect(settled).toBe(false)

    answer({ token: TOKEN })
    const { outcome } = await pending
    expect(outcome.status).toBe('passed')
  })

  it('asks again with a new name when the portal refuses the key', async () => {
    loginOk({ units: ['ENAC'], existingKey: false })
    ipc.portalCreateKey
      .mockRejectedValueOnce({ kind: 'portal-refused', message: 'name taken' })
      .mockResolvedValueOnce({ name: 'DesktopAI-2', token: TOKEN })
    const askKeys = asker({ keyName: 'DesktopAI-2' })

    const { outcome } = await run(runners({ askKeys }), 'rcpKey')

    expect(askKeys).toHaveBeenCalledTimes(1)
    const prompt = askKeys.mock.calls[0][0]
    expect(prompt.branch).toBe('refused')
    expect(ipc.portalCreateKey).toHaveBeenLastCalledWith('DesktopAI-2', 'ENAC')
    expect(outcome).toEqual({
      status: 'passed',
      result: { keyName: 'DesktopAI-2', token: TOKEN },
    })
  })

  it('keeps the create form, not the paste field, when a committed name is refused again', async () => {
    loginOk({ units: ['ENAC'], existingKey: true })
    ipc.portalCreateKey
      .mockRejectedValueOnce({ kind: 'portal-refused', message: 'name taken' })
      .mockRejectedValueOnce({ kind: 'portal-refused', message: 'name taken' })
      .mockResolvedValueOnce({ name: 'MyKey2', token: TOKEN })
    const askKeys = asker((prompt) => Promise.resolve({ keyName: prompt.branch === 'refused' ? 'MyKey' : 'MyKey2' }))

    const { outcome } = await run(runners({ askKeys }), 'rcpKey')

    expect(askKeys).toHaveBeenCalledTimes(2)
    expect(askKeys.mock.calls[0][0].branch).toBe('refused')
    expect(askKeys.mock.calls[1][0].branch).toBe('fresh')
    expect(askKeys.mock.calls[1][0].suggestedKeyName).toBe('MyKey')
    expect(ipc.portalCreateKey).toHaveBeenLastCalledWith('MyKey2', 'ENAC')
    expect(outcome).toEqual({
      status: 'passed',
      result: { keyName: 'MyKey2', token: TOKEN },
    })
  })

  it('names the created key in the trace and forwards its token', async () => {
    loginOk({ units: ['ENAC', 'STI'], existingKey: false })
    ipc.portalCreateKey.mockResolvedValue({ name: 'MyKey', token: TOKEN })
    const askKeys = asker({ unit: 'STI', keyName: 'MyKey' })

    const { outcome, lines } = await run(runners({ askKeys }), 'rcpKey')

    expect(lines.join('\n')).toContain('Creating the RCP key MyKey')
    expect(lines.join('\n')).toContain('The RCP key MyKey is ready')
    expect(lines.join('\n')).not.toContain(TOKEN)
    expect(outcome).toEqual({ status: 'passed', result: { keyName: 'MyKey', token: TOKEN } })
  })

  it('pauses on the manual fallback when the portal login fails', async () => {
    ipc.portalStartLogin.mockImplementation(async () => {
      const handler = ipc.onPortalLogin.mock.calls[0][0]
      handler({ ok: false, error: 'cancelled' })
    })
    const askKeys = asker({ token: TOKEN })

    const { outcome } = await run(runners({ askKeys }), 'rcpKey')

    const prompt = askKeys.mock.calls[0][0]
    expect(prompt.manual).toBe(true)
    expect(outcome).toEqual({
      status: 'passed',
      result: { keyName: 'DesktopAI', token: TOKEN },
    })
    expect(ipc.portalGetForm).not.toHaveBeenCalled()
  })

  it('fails when the manual fallback gives no token', async () => {
    ipc.portalStartLogin.mockRejectedValue({ kind: 'portal', message: 'no window' })

    const { outcome } = await run(runners(), 'rcpKey')

    expect(outcome).toEqual({
      status: 'failed',
      error: { kind: 'portal-auth', message: expect.any(String) },
    })
  })

  it('offers the selectable keys next to the create form', async () => {
    loginOk({ units: ['ENAC'], existingKey: false })
    ipc.portalListKeys.mockResolvedValue([
      { id: 1462, name: 'DesktopAI', pool: 'BASIC' },
      { id: 834, name: 'AiReviewer', pool: 'PREMIUM' },
    ])
    ipc.portalUseKey.mockResolvedValue({ name: 'AiReviewer', token: TOKEN })
    const askKeys = asker({ keyId: 834, keyName: 'AiReviewer' })

    const { outcome, lines } = await run(runners({ askKeys }), 'rcpKey')

    const prompt = askKeys.mock.calls[0][0]
    expect(prompt.branch).toBe('fresh')
    expect(prompt.showExistingKeys).toBe(true)
    expect(prompt.availableKeys).toEqual([
      { id: 1462, name: 'DesktopAI', pool: 'BASIC' },
      { id: 834, name: 'AiReviewer', pool: 'PREMIUM' },
    ])
    expect(ipc.portalCreateKey).not.toHaveBeenCalled()
    expect(ipc.portalUseKey).toHaveBeenCalledWith(834)
    expect(outcome).toEqual({ status: 'passed', result: { keyName: 'AiReviewer', token: TOKEN } })
    expect(secrets.registerSecret).toHaveBeenCalledWith(TOKEN)
    expect(lines.join('\n')).toContain('Reusing the existing RCP key AiReviewer')
    expect(lines.join('\n')).not.toContain(TOKEN)
  })

  it('keeps creating a key when the key list does not load', async () => {
    loginOk({ units: ['ENAC'], existingKey: false })
    ipc.portalListKeys.mockRejectedValue({ kind: 'network', message: 'offline' })
    ipc.portalCreateKey.mockResolvedValue({ name: 'DesktopAI', token: TOKEN })
    const askKeys = asker()

    const { outcome } = await run(runners({ askKeys }), 'rcpKey')

    expect(askKeys).not.toHaveBeenCalled()
    expect(ipc.portalCreateKey).toHaveBeenCalledWith('DesktopAI', 'ENAC')
    expect(outcome.status).toBe('passed')
  })

  it('keeps the create form with the entered name and unit on a network failure', async () => {
    loginOk({ units: ['ENAC', 'STI'], existingKey: false })
    ipc.portalListKeys.mockResolvedValue([{ id: 1462, name: 'DesktopAI', pool: 'BASIC' }])
    ipc.portalCreateKey
      .mockRejectedValueOnce({ kind: 'network', message: 'The creation request failed.' })
      .mockResolvedValueOnce({ name: 'MyKey', token: TOKEN })
    const askKeys = asker({ unit: 'STI', keyName: 'MyKey' })

    const { outcome } = await run(runners({ askKeys }), 'rcpKey')

    expect(askKeys).toHaveBeenCalledTimes(2)
    const retry = askKeys.mock.calls[1][0]
    expect(retry.manual).toBe(false)
    expect(retry.branch).toBe('fresh')
    expect(retry.suggestedKeyName).toBe('MyKey')
    expect(retry.unit).toBe('STI')
    expect(retry.showExistingKeys).toBe(true)
    expect(retry.availableKeys).toEqual([{ id: 1462, name: 'DesktopAI', pool: 'BASIC' }])
    expect(retry.error).toContain('The creation request failed.')
    expect(retry.error?.toLowerCase()).toContain('retry')
    expect(ipc.portalCreateKey).toHaveBeenLastCalledWith('MyKey', 'STI')
    expect(outcome).toEqual({
      status: 'passed',
      result: { keyName: 'MyKey', token: TOKEN },
    })
  })

  it('points at a re-login when the session expires during creation', async () => {
    loginOk({ units: ['ENAC'], existingKey: false })
    ipc.portalCreateKey
      .mockRejectedValueOnce({ kind: 'portal-auth', message: 'The session ended.' })
      .mockResolvedValueOnce({ name: 'DesktopAI', token: TOKEN })
    const askKeys = asker({ keyName: 'DesktopAI' })

    const { outcome } = await run(runners({ askKeys }), 'rcpKey')

    const retry = askKeys.mock.calls[0][0]
    expect(retry.manual).toBe(false)
    expect(retry.error).toContain('The session ended.')
    expect(retry.error).toContain('Sign in')
    expect(outcome.status).toBe('passed')
  })
})