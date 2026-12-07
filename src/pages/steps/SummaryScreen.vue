<script setup lang="ts">
import { computed, onMounted, ref } from 'vue'
import { useI18n } from 'vue-i18n'
import { EpflAlert, EpflButton } from '../../kit'
import { janStatus, launchJan, quitApp, type AppError } from '../../lib/ipc'
import { JAN_DOCS_URL } from '../../lib/links'
import { useFlow } from '../../stores/flow'

const emit = defineEmits<{ 'open-url': [url: string] }>()
const { t } = useI18n()
const { results, channel } = useFlow()

const janInstalled = ref(Boolean(results.jan))
const launchError = ref<AppError | null>(null)

onMounted(async () => {
  try {
    janInstalled.value = (await janStatus(channel.value)).installed
  } catch {
    janInstalled.value = false
  }
})

const janText = computed(() =>
  results.jan ? t('summary.version', { version: results.jan.version ?? '' }) : t('summary.notInstalled'),
)

const configPaths = computed(() =>
  [
    { label: t('summary.settings'), path: results.jan?.configPath },
    { label: t('summary.jan'), path: results.jan?.path },
  ].filter((entry) => entry.path),
)

const launchWarning = computed(() => (results.jan?.status === 'warning' ? results.jan.detail : undefined))

const networkText = computed(() => t(`trace.status.${results.network?.status ?? 'pending'}`))

const launch = async () => {
  launchError.value = null
  try {
    await launchJan(channel.value)
  } catch (cause) {
    launchError.value = cause as AppError
  }
}
</script>

<template>
  <section>
    <h2 class="summary-title">{{ t('summary.title') }}</h2>

    <dl class="summary-list">
      <div class="summary-row">
        <dt>{{ t('stepTitles.network') }}</dt>
        <dd>{{ networkText }}</dd>
      </div>
      <div class="summary-row">
        <dt>{{ t('summary.keyName') }}</dt>
        <dd>{{ results.rcpKey?.keyName ?? t('summary.noKey') }}</dd>
      </div>
      <div class="summary-row">
        <dt>{{ t('summary.jan') }}</dt>
        <dd>{{ janText }}</dd>
      </div>
    </dl>

    <EpflAlert v-if="launchWarning" variant="info">
      {{ t('summary.launchFailed', { message: launchWarning }) }}
    </EpflAlert>

    <div v-if="configPaths.length" class="paths">
      <div class="epfl-eyebrow">{{ t('summary.configPaths') }}</div>
      <ul>
        <li v-for="entry in configPaths" :key="entry.label">
          {{ entry.label }}: <code>{{ entry.path }}</code>
        </li>
      </ul>
    </div>

    <EpflAlert v-if="launchError" variant="danger">
      {{ t('common.error', { message: launchError.message }) }}
    </EpflAlert>

    <p v-else-if="!janInstalled">{{ t('jan.missing') }}</p>

    <div class="actions">
      <EpflButton :disabled="!janInstalled" @click="launch">{{ t('summary.launch') }}</EpflButton>
      <EpflButton variant="secondary" @click="emit('open-url', JAN_DOCS_URL)">
        {{ t('summary.docsLink') }}
      </EpflButton>
      <EpflButton variant="secondary" @click="quitApp()">{{ t('summary.close') }}</EpflButton>
    </div>
  </section>
</template>

<style scoped>
.summary-title {
  margin: 0 0 var(--space-2);
  font-size: var(--fs-h4);
}

.summary-list {
  margin: var(--space-3) 0;
  display: flex;
  flex-direction: column;
  gap: var(--space-2);
}

.summary-row {
  display: flex;
  gap: var(--space-3);
  padding-bottom: var(--space-2);
  border-bottom: var(--border-w) solid var(--border-subtle);
}

.summary-row dt {
  width: 14rem;
  flex-shrink: 0;
  color: var(--fg-muted);
}

.summary-row dd {
  margin: 0;
}

.paths {
  margin: var(--space-3) 0;
}

.paths ul {
  margin: 0;
  padding-left: var(--space-4);
}

.actions {
  display: flex;
  gap: var(--space-2);
  margin-top: var(--space-3);
}
</style>
