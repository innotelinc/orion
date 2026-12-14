import type { Pool } from '../types'

/**
 * One pool per filesystem, whatever the API sent.
 *
 * Every view sums `storage.pools`, and orion-api has reported the data volume
 * and / as two rows when they are the same device — that doubles the capacity
 * and the used figure the desktop draws. The API dedupes after 2026-12-14, but
 * a browser talking to an older build should still not show twice the disk.
 */
export function onePoolPerFilesystem(pools: Pool[]): Pool[] {
  const seen = new Set<string>()
  return pools.filter((pool) => {
    if (!pool.source) return true
    const filesystem = `${pool.source}:${pool.totalBytes}`
    if (seen.has(filesystem)) return false
    seen.add(filesystem)
    return true
  })
}
