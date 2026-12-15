<script setup lang="ts">
import { onMounted, onUnmounted, ref } from 'vue'
import { ArrowRightIcon, CpuChipIcon, Square3Stack3DIcon, CircleStackIcon } from '@heroicons/vue/24/outline'
import ClusterMainLayout from '@/components/ClusterMainLayout.vue'
import { useClusterDataPoller } from '@/composables/DataPoller'
import type { ClusterStats } from '@/composables/gateway/types/cluster'
import UsageMeter from './UsageMeter.vue'

interface Hardware {
  updated: string
  free: { gpu?: number; cpu?: number; ram?: number }
  cpu: number
  ram: { used: number; total: number }
  gpus: { index: number; model: string; load: number | null; used: number | null; total: number | null }[]
}
interface Storage {
  scope: 'home' | 'quota'
  used: number
  hard?: number
  soft?: number
  limit?: 'unknown' | 'unset'
}

const { cluster } = defineProps<{ cluster: string }>()
const { data: stats } = useClusterDataPoller<ClusterStats>(cluster, 'stats', 10000)
const hw = ref<Hardware>()
const disk = ref<Storage & { data?: Storage | null }>()
const hwError = ref(false)
const diskError = ref(false)
const controller = new AbortController()
let refresh: number
let storageRefresh: number

async function read(path: string) {
  const response = await fetch(import.meta.env.BASE_URL + 'api/' + path, {
    cache: 'no-store', signal: controller.signal
  })
  if (response.redirected || response.status === 401) {
    window.location.replace(import.meta.env.BASE_URL + 'auth/login')
    throw new Error('Session expired')
  }
  if (!response.ok) throw new Error(path)
  return response.json()
}

async function hardware() {
  try {
    const sample: Hardware = await read('hardware')
    hwError.value = Date.now() - Date.parse(sample.updated) > 180000
    hw.value = sample
  } catch {
    hwError.value = true
  }
}

async function storage() {
  try {
    disk.value = await read('storage')
    diskError.value = false
  } catch {
    diskError.value = true
  }
}

onMounted(() => {
  hardware()
  storage()
  refresh = window.setInterval(hardware, 60000)
  storageRefresh = window.setInterval(storage, 300000)
})
onUnmounted(() => {
  controller.abort()
  clearInterval(refresh)
  clearInterval(storageRefresh)
})

function size(bytes: number) {
  return bytes < 2 ** 30 ? (bytes / 2 ** 20).toFixed(1) + ' MiB' : (bytes / 2 ** 30).toFixed(1) + ' GiB'
}
</script>

<template>
  <ClusterMainLayout menu-entry="dashboard" :cluster="cluster" :breadcrumb="[{ title: 'Dashboard' }]">
    <div class="mx-auto max-w-7xl space-y-7 text-gray-900 tabular-nums dark:text-gray-100">
      <header class="flex flex-wrap items-center justify-between gap-3">
        <h1 class="text-2xl font-bold tracking-tight">ダッシュボード</h1>
        <div class="text-sm text-gray-600 dark:text-gray-300">
          <span v-if="hwError" role="alert" class="text-amber-700 dark:text-amber-400">最新の計測値を取得できません　</span>
          <span v-if="hw">{{ new Date(hw.updated).toLocaleTimeString('ja-JP') }} 計測 · 約1分ごとに更新</span>
          <span v-else-if="!hwError">計測値を取得中…</span>
        </div>
      </header>
      <section class="overflow-hidden rounded-xl bg-slate-800 text-white">
        <h2 class="px-5 pt-4 text-sm font-medium text-slate-300">Slurm の空きリソース</h2>
        <div class="grid gap-5 p-5 pt-3 xl:grid-cols-[2fr_1fr]">
          <div class="grid grid-cols-3 gap-2">
            <div v-for="[label, value, unit] in [
              ['GPU', hw?.free.gpu, '枚'], ['CPU', hw?.free.cpu, ''],
              ['RAM', hw?.free.ram == null ? null : (hw.free.ram / 1024).toFixed(1), 'GiB']
            ]" :key="String(label)">
              <div class="text-sm font-semibold text-teal-300">{{ label }}</div>
              <strong class="text-2xl tracking-tight sm:text-3xl">{{ hwError ? '—' : value ?? '—' }}</strong>
              <small class="ml-1 text-slate-300">{{ unit }}</small>
            </div>
          </div>
          <RouterLink :to="{ name: 'jobs', params: { cluster } }"
            class="flex items-center justify-between gap-3 rounded-lg bg-white/10 px-4 py-3 text-sm hover:bg-white/20">
            <span>実行中 <b>{{ stats?.jobs.running ?? '—' }}</b> 件</span>
            <span class="flex items-center gap-1 font-semibold">Jobs <ArrowRightIcon class="size-4" /></span>
          </RouterLink>
        </div>
      </section>
      <section v-if="hw">
        <h2 class="mb-3 text-lg font-semibold">GPU 使用状況</h2>
        <div class="grid gap-4 sm:grid-cols-2 xl:grid-cols-3">
          <article v-for="gpu in hw.gpus" :key="gpu.index" class="panel">
            <h3><Square3Stack3DIcon />GPU {{ gpu.index }}</h3>
            <p class="mt-1 mb-5 text-sm text-gray-600 dark:text-gray-300">{{ gpu.model }}</p>
            <UsageMeter label="使用率" :value="gpu.load" />
            <UsageMeter label="VRAM" :value="gpu.used" :total="gpu.total" />
          </article>
        </div>
      </section>
      <section class="grid gap-4 sm:grid-cols-2 xl:grid-cols-3">
        <article v-if="hw" class="panel">
          <h3><CpuChipIcon />CPU</h3>
          <UsageMeter label="使用率" :value="hw.cpu" />
        </article>
        <article v-if="hw" class="panel">
          <h3><Square3Stack3DIcon />RAM</h3>
          <UsageMeter label="使用量" :value="hw.ram.used" :total="hw.ram.total" />
        </article>
        <article class="panel">
          <h3><CircleStackIcon />自分のストレージ</h3>
          <p v-if="diskError" class="mt-4 text-sm">使用量を取得できません</p>
          <template v-else-if="disk">
            <UsageMeter v-if="disk.hard" label="ホーム (~)" :value="disk.used / 2**20" :total="disk.hard / 2**20" />
            <p v-else class="mt-4 text-sm">
              ホーム (~) <b>{{ size(disk.used) }}</b> · {{ disk.limit === 'unknown' ? '上限不明' : '上限未設定' }}
            </p>
            <UsageMeter v-if="disk.data?.hard" label="データ (~/data)" :value="disk.data.used / 2**20" :total="disk.data.hard / 2**20" />
            <p v-else-if="disk.data" class="mt-4 text-sm">データ (~/data) <b>{{ size(disk.data.used) }}</b> · 上限未設定</p>
            <p v-else class="mt-4 text-sm">データ (/data1) · 取得不可</p>
            <p class="mt-2 text-xs text-gray-500 dark:text-gray-400">
              {{ disk.scope === 'home' ? 'ホーム内の本人所有分' : 'ユーザークォータ' }} · 約5分ごとに更新
              <span v-if="disk.soft"> · ソフト上限 {{ size(disk.soft) }}</span>
            </p>
          </template>
          <p v-else class="mt-4 text-sm">使用量を集計中…</p>
        </article>
      </section>
    </div>
  </ClusterMainLayout>
</template>

<style scoped>
@reference "../style.css";
.panel { @apply rounded-xl border border-gray-200 bg-white p-5 shadow-xs dark:border-gray-700 dark:bg-gray-900; }
h3 { @apply flex items-center gap-2 font-semibold; }
h3 svg { @apply size-5 text-slate-500 dark:text-slate-300; }
</style>
