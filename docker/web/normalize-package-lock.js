'use strict'

const fs = require('fs')

const lockfile = process.argv[2]
if (!lockfile) {
  throw new Error('package-lock.json path is required')
}

const legacyRegistryHosts = new Set([
  'registry.npm.taobao.org',
  'registry.nlark.com',
  'registry.npmmirror.com'
])

const lock = JSON.parse(fs.readFileSync(lockfile, 'utf8'))
const removedByHost = {}

function removeLegacyResolvedUrls (value) {
  if (!value || typeof value !== 'object') {
    return
  }

  if (typeof value.resolved === 'string' && /^https?:/.test(value.resolved)) {
    const host = new URL(value.resolved).hostname
    if (legacyRegistryHosts.has(host)) {
      delete value.resolved
      removedByHost[host] = (removedByHost[host] || 0) + 1
    }
  }

  Object.values(value).forEach(removeLegacyResolvedUrls)
}

removeLegacyResolvedUrls(lock)
fs.writeFileSync(lockfile, `${JSON.stringify(lock, null, 2)}\n`)

const total = Object.values(removedByHost).reduce((sum, count) => sum + count, 0)
process.stdout.write(`Removed ${total} legacy npm registry URLs from ${lockfile}\n`)
