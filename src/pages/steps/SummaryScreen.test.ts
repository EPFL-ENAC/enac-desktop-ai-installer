import { beforeEach, describe, expect, it, vi } from 'vitest'
import { createSSRApp, h } from 'vue'
import { renderToString } from 'vue/server-renderer'
import { createI18n } from 'vue-i18n'

vi.mock('@tauri-apps/api/core', () => ({ invoke: vi.fn() }))
vi.mock('@tauri-apps/api/event', () => ({ listen: vi.fn() }))

const { results } = vi.hoisted(() => ({
  results: {} as Record<
    string,
    {
      status: string
      version?: string
      keyName?: string
      ok?: boolean
      path?: string
      configPath?: string
      detail?: string
    }
  >,
}))

vi.mock('../../stores/flow', () => ({ useFlow: () => ({ results, channel: { value: 'stable' } }) }))

import SummaryScreen from './SummaryScreen.vue'
import en from '../../i18n/en.json'

const render = (): Promise<string> => {
  const app = createSSRApp({ render: () => h(SummaryScreen) })
  app.use(
    createI18n({
      legacy: false,
      locale: 'en',
      messages: { en },
      missingWarn: false,
      fallbackWarn: false,
    }),
  )
  return renderToString(app)
}

beforeEach(() => {
  for (const id of Object.keys(results)) delete results[id]
  results.network = { status: 'passed' }
  results.rcpKey = { status: 'passed', keyName: 'DesktopAI-live' }
  results.jan = {
    status: 'passed',
    version: '0.6.0',
    path: '/opt/Jan',
    configPath: '~/.local/share/Jan/data/settings.json',
    ok: true,
  }
})

describe('SummaryScreen list', () => {
  it('lists the three main steps in order, then the launch button', async () => {
    const markup = await render()

    const labels = [en.stepTitles.network, en.summary.keyName, en.summary.jan]
    for (const label of labels) expect(markup).toContain(label)

    const positions = labels.map((label) => markup.indexOf(label))
    expect(positions).toEqual([...positions].sort((a, b) => a - b))

    expect(markup).toContain('0.6.0')
    expect(markup).toContain('DesktopAI-live')
    expect(markup).toContain(en.summary.launch)
  })

  it('lists the Jan settings path before the Jan path', async () => {
    const markup = await render()

    expect(markup).toContain(en.summary.settings)
    expect(markup).toContain('~/.local/share/Jan/data/settings.json')
    expect(markup).toContain('/opt/Jan')
    expect(markup.indexOf('~/.local/share/Jan/data/settings.json')).toBeLessThan(
      markup.indexOf('/opt/Jan<'),
    )
  })

  it('tells the user to start Jan when the automatic start failed', async () => {
    results.jan = { status: 'warning', version: '0.6.0', path: '/opt/Jan', detail: 'no display' }

    const markup = await render()

    expect(markup).toContain('no display')
    expect(markup).toContain(en.summary.launch)
  })

  it('shows no warning on a clean run', async () => {
    expect(await render()).not.toContain('epfl-alert')
  })

  it('links to the Jan documentation', async () => {
    expect(await render()).toContain(en.summary.docsLink)
  })

  it('puts the close button after the launch and documentation buttons', async () => {
    const markup = await render()

    const close = markup.indexOf(`>${en.summary.close}<`)
    expect(close).toBeGreaterThan(-1)
    expect(close).toBeGreaterThan(markup.indexOf(`>${en.summary.launch}<`))
    expect(close).toBeGreaterThan(markup.indexOf(`>${en.summary.docsLink}<`))
  })

  it('keeps the smoke test line and the intro heading off the page', async () => {
    const markup = await render()

    expect(markup).not.toContain('Smoke test')
    expect(markup).not.toContain('Here is what this installer did')
  })
})
