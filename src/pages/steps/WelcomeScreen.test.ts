import { describe, expect, it, vi } from 'vitest'
import { createSSRApp, h, ref } from 'vue'
import { renderToString } from 'vue/server-renderer'
import { createI18n } from 'vue-i18n'

vi.mock('vue-router', () => ({ useRouter: () => ({ push: vi.fn() }) }))

const { flow } = vi.hoisted(() => ({ flow: {} as Record<string, unknown> }))
vi.mock('../../stores/flow', () => ({ useFlow: () => flow }))

import WelcomeScreen from './WelcomeScreen.vue'
import en from '../../i18n/en.json'

const render = (channel: string): Promise<string> => {
  Object.assign(flow, { state: ref('idle'), channel: ref(channel), start: vi.fn() })
  const app = createSSRApp({ render: () => h(WelcomeScreen) })
  app.use(createI18n({ legacy: false, locale: 'en', messages: { en } }))
  return renderToString(app)
}

const startButton = (markup: string): string =>
  markup.match(/<button[^>]*>/)?.[0] ?? ''

describe('WelcomeScreen channel', () => {
  it('starts stable without a warning', async () => {
    const markup = await render('stable')
    expect(markup).not.toContain(en.welcome.channel.unverified)
    expect(startButton(markup)).not.toContain('disabled')
  })

  it('warns on nightly and blocks start until the user accepts', async () => {
    const markup = await render('nightly')
    expect(markup).toContain(en.welcome.channel.unverified)
    expect(markup).toContain(en.welcome.channel.acceptUnverified)
    expect(startButton(markup)).toContain('disabled')
  })
})
