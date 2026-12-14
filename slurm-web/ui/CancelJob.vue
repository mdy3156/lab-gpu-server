<script setup lang="ts">
import { ref } from 'vue'
import type { SlurmJob } from '@/composables/gateway/slurm/types'

const emit = defineEmits<{ cancelled: [id: string] }>()
const dialog = ref<HTMLDialogElement>()
const password = ref('')
const error = ref('')
const busy = ref(false)
const requested = ref('')
const array = ref('')
const task = ref('')
const confirm = ref<{ id: string; name: string; owner: string; state: string; stamp: string; xsrf: string }>()
const headers = { Accept: 'application/json' }
const url = (id: string) => import.meta.env.BASE_URL + 'manage/' + id

function open(job: SlurmJob) {
  error.value = password.value = array.value = task.value = ''
  confirm.value = undefined
  const parent = typeof job.array_job_id === 'number' ? job.array_job_id : job.array_job_id?.number
  const element = job.array_task_id
  dialog.value!.showModal()
  if (parent && (!element?.set || element.infinite)) {
    array.value = String(parent)
    return
  }
  preview(parent && element ? parent + '_' + element.number : String(job.job_id))
}
defineExpose({ open })

async function preview(id: string) {
  requested.value = id
  error.value = ''
  busy.value = true
  try {
    const response = await fetch(url(id), { headers, redirect: 'error' })
    if (!response.ok) throw new Error()
    const data = await response.json()
    if (data.id !== id) throw new Error()
    confirm.value = data
  } catch {
    error.value = '対象を確認できません。ジョブの状態と操作権限を確認してください。'
  } finally {
    busy.value = false
  }
}

async function cancel() {
  const job = confirm.value
  if (!job || busy.value) return
  busy.value = true
  error.value = ''
  try {
    const response = await fetch(url(job.id), {
      method: 'POST', headers, redirect: 'error',
      body: new URLSearchParams({ action: 'cancel', stamp: job.stamp, _xsrf: job.xsrf, password: password.value })
    })
    if (response.status === 204) {
      dialog.value!.close()
      emit('cancelled', job.id)
    } else if (response.status === 403) {
      error.value = '認証できません。パスワードを確認してください。'
    } else {
      throw new Error()
    }
  } catch {
    confirm.value = undefined
    error.value = '停止を確認できません。一覧でジョブの状態を確認してください。'
  } finally {
    password.value = ''
    busy.value = false
  }
}
</script>

<template>
  <dialog ref="dialog" aria-labelledby="cancel-title" @cancel="busy && $event.preventDefault()" @close="password = ''"
    class="m-auto w-[min(26rem,92vw)] rounded-xl bg-white p-6 text-gray-900 shadow-xl backdrop:bg-slate-950/55 dark:bg-gray-800 dark:text-gray-100">
    <h2 id="cancel-title" class="text-lg font-bold">ジョブ #{{ confirm?.id || array || requested }} の停止</h2>
    <form v-if="confirm" id="cancel-job" @submit.prevent="cancel">
      <p class="mt-4 break-all font-semibold">{{ confirm.name }}</p>
      <p class="mt-1 text-sm">{{ confirm.owner }} · {{ confirm.state }}</p>
      <p class="my-4 text-sm">このジョブをキャンセルします。停止後は元に戻せません。</p>
      <label class="text-sm font-medium">自分の Linux パスワード
        <input v-model="password" type="password" required autocomplete="current-password" :disabled="busy"
          class="mt-2 block w-full rounded-md border-gray-400 dark:bg-gray-900" />
      </label>
    </form>
    <form v-else-if="array" id="select-task" @submit.prevent="preview(array + '_' + task)">
      <label class="mt-4 block text-sm">停止する配列タスクの番号
        <input v-model="task" required inputmode="numeric" pattern="0|[1-9][0-9]{0,9}"
          class="mt-2 block w-full rounded-md dark:bg-gray-900" />
      </label>
    </form>
    <p v-if="busy" role="status" class="mt-4 text-sm">処理中…</p>
    <p v-if="error" role="alert" class="mt-4 text-sm text-red-700 dark:text-red-300">{{ error }}</p>
    <div class="mt-6 flex justify-end gap-3 text-sm font-semibold">
      <button class="rounded-md border px-4 py-2" type="button" :disabled="busy" @click="dialog?.close()">閉じる</button>
      <button v-if="confirm" class="rounded-md bg-red-700 px-4 py-2 text-white hover:bg-red-800 disabled:opacity-50"
        type="submit" form="cancel-job" :disabled="busy">停止する</button>
      <button v-else-if="array" type="submit" form="select-task" :disabled="busy"
        class="rounded-md bg-slate-700 px-4 py-2 text-white">対象を確認</button>
    </div>
  </dialog>
</template>
