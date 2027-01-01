// Copyright (c) 2026 tmacinc
// Licensed under CC BY-NC-SA 4.0

package com.meshcore.team.mesh

/**
 * When to send so as to keep to a CAP slot. Times are Unix milliseconds.
 * iOS uses SlotSchedule in cap_slots.dart: keep them the same.
 */
class SlotSchedule(private val slot: Int, intervalSeconds: Int) {
    private val intervalMs = intervalSeconds * 1000L
    private val periodMs = if (intervalSeconds == 30) 30_000L else 60_000L

    /** Middle of the slot's turn nearest to one interval after the last update. */
    fun first(nowMs: Long, lastSentMs: Long): Long {
        val offset = slot * SLOT_MS + SLOT_MS / 2
        val due = lastSentMs + intervalMs
        val cycle = Math.round((due - offset).toDouble() / periodMs)
        return after(nowMs, cycle * periodMs + offset, periodMs)
    }

    /** The turn after the one at [middleMs]. */
    fun next(nowMs: Long, middleMs: Long): Long = after(nowMs, middleMs + intervalMs, intervalMs)

    /** Middle of the next slot nobody else holds, for an update because of distance. */
    fun nextFree(nowMs: Long, taken: Set<Int>): Long? {
        val count = periodMs / SLOT_MS
        val from = nowMs / SLOT_MS
        for (i in from until from + 2 * count) {
            val middle = i * SLOT_MS + SLOT_MS / 2
            val s = (i % count).toInt()
            if (middle > nowMs + JITTER_MS && (s == slot || s !in taken)) return middle
        }
        return null
    }

    private fun after(nowMs: Long, middleMs: Long, stepMs: Long): Long {
        var middle = middleMs
        while (middle <= nowMs + JITTER_MS) middle += stepMs
        return middle
    }

    companion object {
        private const val SLOT_MS = 2_000L

        /** A phone sends at the middle of its slot, plus or minus this at random. */
        const val JITTER_MS = 500L
    }
}
