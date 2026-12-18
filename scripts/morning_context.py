#!/usr/bin/env python3
"""Collect last-24h session activity from Hermes state.db for the morning brief.
Emits stable, plain-text context (no timestamps in output body beyond date).
"""
import sqlite3, os, time, sys

DB = os.path.expanduser('~/.hermes/state.db')
NOW = time.time()
DAY = 86400
SINCE = NOW - DAY

def ts(t):
    return time.strftime('%H:%M', time.localtime(t)) if t else '?'

try:
    conn = sqlite3.connect(f'file:{DB}?mode=ro', uri=True)
except Exception as e:
    print(f'Morning context unavailable: {e}')
    sys.exit(0)

rows = conn.execute(
    'SELECT id, display_name, source, model, message_count, tool_call_count, '
    'input_tokens, output_tokens, reasoning_tokens, started_at, ended_at, end_reason '
    'FROM sessions WHERE started_at >= ? ORDER BY started_at DESC',
    (SINCE,)).fetchall()

print(f'Sessions started in the last 24h: {len(rows)}')
print('=' * 60)
for r in rows:
    sid, name, src, model, msgs, tools, inp, outp, reas, st, en, reason = r
    display = (name or sid)[:40]
    status = 'ACTIVE' if en is None else f'ended({reason or "?"})'
    print(f'- {display} [{src}] model={model} msgs={msgs} tools={tools}')
    print(f'    tokens: in={inp} out={outp} reasoning={reas} | {ts(st)}-{ts(en)} {status}')

tot = conn.execute(
    'SELECT COUNT(*), COALESCE(SUM(message_count),0), COALESCE(SUM(tool_call_count),0), '
    'COALESCE(SUM(input_tokens),0), COALESCE(SUM(output_tokens),0) '
    'FROM sessions WHERE started_at >= ?', (SINCE,)).fetchone()

print('=' * 60)
print(f'Totals: {tot[0]} sessions | {tot[1]} msgs | {tot[2]} tool calls | '
      f'{tot[3]} in-tok | {tot[4]} out-tok')

# OpenCode Go subscription quota (dollar-based caps: 5h=$12, 7d=$30, 30d=$60)
# 4-tuples: input, output, cache-read, cache-write ($/1M). Verified 2026-08-15 (skill ref).
# Go pricing ($ per 1M tokens): input, output, cache_read, cache_write.
# VERIFIED 2026-09-19 from the live Go pricing table (opencode.ai/docs, page
# "Last updated: Sep 19, 2026") - supersedes the 2026-08-11 copy. Corrections that
# mattered: glm-5.3-flash and qwen3.8-flash were priced ~9-13x too HIGH (meter
# overcounted), longcat-2.0 ~4.7x high, muse-spark * ~5x high, hy4-preview ~6x LOW,
# and every DeepSeek model was undercounted (output 2.1x, pro cache-read 6x).
# DeepSeek models now bill PEAK/OFF-PEAK (peak = 01:00-04:00 + 06:00-10:00 UTC,
# Mon-Fri; weekends always off-peak). session_model_usage keeps only first/last_seen
# aggregates, so per-call tiering is impossible: DeepSeek entries below are
# time-weighted blends (0.792 off-peak + 0.208 peak) so the meter
# is neither optimistic nor inflated. Exact pairs are in DS_PEAK_TIERS.
GO_RATES = {
    # --- non-tiered, verified 2026-09-19 ---
    'claude-haiku-5-5': (0.10, 0.50, 0.01, 0.125),    # VERIFIED 2026-10-08 live Go docs: ≤100K tier; >100K: 0.50/2.50/0.05/0.625; $15/mo, 3850 req/5h
    # --- non-tiered, VERIFIED 2026-10-29 from live https://opencode.ai/docs/go pricing table ---
    'gemini-4-argon':   (4.00, 20.00, 0.20, 0.0),     # list price (50%-off promo ended 2026-11-30; verified 2026-12-04 via go/v1 models API: input 4, output 20, cache read 0.2, no cache-write); 30d bucket $30-120 tiers
    'kimi-k3.1-pro':    (2.00, 10.00, 0.20, 2.00),    # $15/mo tier listed; cheaper than kimi-k3 despite the .pro name
    'minimax-m3.1-flash': (0.15, 0.60, 0.015, 0.0),   # no cache-write charge; $20/mo tier
    'iceman-contributor-free': (0.0, 0.0, 0.0, 0.0),  # Free / Unlimited (limited time); also on zen/go paid catalog
    'gemini-4-argon-contributor': (0.10, 0.20, 0.002, 0.0),  # GUESS ~ muse-spark-1.3-contributor (contributor tier = discounted for training rights); NEW on Go paid catalog 2026-10-14, absent from docs pricing table
    'ling-3.1-flash-free': (0.0, 0.0, 0.0, 0.0),      # free; legacy: removed from free/zen catalog 2026-10-14, kept for historical rows
    'glm-5.3-flash':    (0.15, 0.50, 0.03, 0.0),      # $60/mo, 6320 req/5h
    'glm-5.3':          (1.40, 4.40, 0.26, 0.0),      # $15/mo, only 220 req/5h
    'glm-5.2':          (1.40, 4.40, 0.26, 0.0),      # $60/mo
    'glm-5.1':          (1.40, 4.40, 0.26, 0.0),      # $60/mo
    'glm-5':            (1.40, 4.40, 0.26, 0.0),      # GUESS ~ glm-5.1
    'kimi-k3':          (3.00, 15.00, 0.30, 3.00),     # $15/mo, only 110 req/5h
    'kimi-k2.7-code':   (0.95, 4.00, 0.19, 0.0),      # $60/mo
    'kimi-k2.6':        (0.95, 4.00, 0.16, 0.0),      # $60/mo
    'kimi-k2.5':        (0.95, 4.00, 0.16, 0.0),      # GUESS ~ kimi-k2.6
    'longcat-2.0':      (0.30, 1.20, 0.006, 0.0),     # $60/mo, 11400 req/5h
    'longcat-2.5':      (0.30, 1.20, 0.006, 0.0),     # GUESS ~ longcat-2.0 (appeared on zen/go paid catalog 2026-11-22, no docs pricing row; longcat-2.0 and longcat-2.5-free dropped from catalogs same day)
    'longcat-2.5-preview-free': (0.0, 0.0, 0.0, 0.0),  # free preview 09-26; gated 403 outside OpenCode; also on zen/go paid catalog
    'longcat-2.5-free': (0.0, 0.0, 0.0, 0.0),         # free Zen SKU (seen on zen/go paid30 11-13, no $ cap tier); probe 11-13: 429 FreeUsageLimitError (account-wide free quota)
    'mimo-v2.5':        (0.14, 0.28, 0.0028, 0.0),    # $60/mo, 30100 req/5h
    'mimo-v2.5-pro':    (0.435, 0.87, 0.003625, 0.0),  # $15/mo
    'mimo-v2.6-flash':   (0.14, 0.28, 0.0028, 0.0),   # verified 09-22 live docs; ~mimo-v2.5; $60/mo, 30100 req/5h
    'mimo-v2.6-pro':     (0.435, 0.87, 0.003625, 0.0),  # verified 09-22 live docs; ~mimo-v2.5-pro; $15/mo
    'mimo-v2-pro':      (0.435, 0.87, 0.003625, 0.0),  # GUESS ~ mimo-v2.5-pro
    'mimo-v2-omni':     (0.435, 0.87, 0.003625, 0.0),  # GUESS ~ mimo-v2.5-pro
    'minimax-m3':       (0.30, 1.20, 0.06, 0.0),      # $60/mo
    'minimax-m2.7':     (0.30, 1.20, 0.06, 0.375),    # $60/mo
    'minimax-m2.5':     (0.30, 1.20, 0.06, 0.375),    # $60/mo
    'muse-spark-1.3-contributor': (0.10, 0.20, 0.002, 0.0),  # $60/mo, 45300 req/5h; trains on your data
    'muse-spark-1.2-contributor': (0.10, 0.20, 0.002, 0.0),  # $60/mo; trains on your data
    'qwen3.8-max':      (2.00, 6.00, 0.25, 2.50),     # $15/mo
    'qwen4-max':        (1.50, 4.50, 0.075, 1.875),   # catalog 12-10: 1.5/4.5/0.075; cache-write 1.875 (5m tier, 1h = 3.0) — was 2.0/6.0/0.25/2.5 guess
    'qwen3.8-flash':    (0.15, 0.47, 0.016, 0.20),    # $30/mo, 5400 req/5h
    'qwen3.7-max':      (2.50, 7.50, 0.50, 3.125),    # $30/mo
    'qwen3.7-plus':     (0.40, 1.60, 0.04, 0.50),     # $60/mo; >256K tokens: 1.20 / 4.80 / 0.12 / 1.50
    'qwen3.6-plus':     (0.50, 3.00, 0.05, 0.625),    # $60/mo
    'qwen3.5-plus':     (0.50, 3.00, 0.05, 0.625),    # GUESS ~ qwen3.6-plus
    'hy3':              (0.14, 0.58, 0.035, 0.0),     # $60/mo
    'hy3-preview':      (0.14, 0.58, 0.035, 0.0),     # GUESS ~ hy3
    'hy4-preview':      (0.834, 2.501, 0.042, 0.0),   # $30/mo
    'hy4':              (0.834, 2.501, 0.042, 0.0),   # GUESS ~ hy4-preview (hy4-preview graduated to 'hy4' on the paid catalog 2026-11-08; no docs pricing row yet); $30/mo assumed
    'hy4-flash-free':   (0.0, 0.0, 0.0, 0.0),         # GUESS free Zen SKU (new 11-16, free-tier sibling of hy4; also listed on zen/go paid catalog; free SKUs on that catalog bill $0); probe 11-16: 429 FreeUsageLimitError (account-wide free quota)
    'gpt-5.6-luna':     (0.20, 1.20, 0.02, 0.25),     # <=272K tier; >272K tokens: 0.40 / 1.80 / 0.04 / 0.50; $15/mo
    'gpt-6-luna':       (0.10, 0.50, 0.01, 0.125),    # <=272K: 0.10/0.50/0.01/0.125; >272K: 0.20/0.75/0.02/0.25; $15/mo
    'grok-4.6':         (2.00, 6.00, 0.50, 0.0),      # <=200K tier; >200K tokens: 4.00 / 12.00 / 1.00; $15/mo
    'grok-4.7':         (2.00, 6.00, 0.50, 0.0),      # verified 09-22 live docs; <=200K tier; >200K tokens: 4.00 / 12.00 / 1.00; $15/mo, 169 req/5h
    'grok-4.5':         (2.00, 6.00, 0.50, 0.0),      # GUESS ~ grok-4.6; legacy: absent from live catalog 2026-10-06, kept for historical rows
    'omen-alpha':       (0.20, 0.66, 0.04, 0.0),      # promo model, not on the pricing table
    'union-alpha':      (0.20, 0.66, 0.04, 0.0),      # GUESS ~ omen-alpha
    'cat-jam-free':     (0.0, 0.0, 0.0, 0.0),         # free Zen model (new 10-13, paid39/zen85); REMOVED from free+zen+go catalogs 2026-10-16, kept for historical rows; FreeTierError 403 outside OpenCode client
    'deepseek-v4.1-flash-free': (0.0, 0.0, 0.0, 0.0),  # free Zen SKU (new 10-15; free sibling of deepseek-v4.1-flash); FreeTierError 403 outside OpenCode client
    'nemotron-3.5-super-vl-free': (0.0, 0.0, 0.0, 0.0),  # free Zen SKU (new 10-15, VL sibling of nemotron-3.5-lightning-free); FreeTierError 403 outside OpenCode client
    'beam-free':        (0.0, 0.0, 0.0, 0.0),         # free Zen SKU (new 10-16; free tier + zen/v1 + zen/go paid catalog); FreeTierError 403 outside OpenCode client; RETIRED from zen+go catalogs 2026-12-01 (id gone)
    'beam-contributor': (0.0, 0.0, 0.0, 0.0),         # DOCS-FREE (not guessed): opencode.ai/docs/go "Beam Contributor: Free"; go/v1 paid catalog only, requires workspace toggle "Allow paid endpoints that train on request data". probe 2026-12-01: go/v1 400 privacy-gate, zen/v1 400 "Model is unavailable"
    'crouton-alpha-free': (0.0, 0.0, 0.0, 0.0),       # free Zen SKU (new 11-08; free tier + zen/v1 + also on zen/go paid catalog); probe 11-08: 429 FreeUsageLimitError (account-wide free quota)
    'iceman-free':      (0.0, 0.0, 0.0, 0.0),         # free Zen SKU (new 11-08; free-tier sibling of iceman-contributor-free); probe 11-08: 429 FreeUsageLimitError
    'inkling-2-small-free': (0.0, 0.0, 0.0, 0.0),     # free Zen SKU (new 11-08; free tier + zen/v1 only, no paid sibling); probe 11-08: 429 FreeUsageLimitError
    'glm-5.3-flash-free': (0.0, 0.0, 0.0, 0.0),       # free Zen SKU (new 10-16; free sibling of paid glm-5.3-flash; free tier + zen/v1 only); FreeTierError 403 outside OpenCode client
    'flint-40b-free':   (0.0, 0.0, 0.0, 0.0),         # free Zen SKU (free tier + zen/v1, no paid sibling); probe 11-16: 429 FreeUsageLimitError (account-wide free quota)
    'jev-1.13-free':    (0.0, 0.0, 0.0, 0.0),         # GUESS free SKU (new 11-22 on zen/v1; paid sibling 'jev-1.13' @ zen/go); probe 11-22: 429 FreeUsageLimitError
    'tidepool-alpha-free': (0.0, 0.0, 0.0, 0.0),      # GUESS free SKU (new 11-22, zen/v1 only, no paid sibling); REMOVED from free+zen catalogs 2026-11-28, kept for historical rows; probe 11-22: 429 FreeUsageLimitError
    'seaglass-alpha-free': (0.0, 0.0, 0.0, 0.0),      # GUESS free SKU (new 11-28, replaced tidepool-alpha-free in free tier + zen/v1, no paid sibling); probe 11-28: 429 FreeUsageLimitError
    'hungerg-free':     (0.0, 0.0, 0.0, 0.0),         # GUESS free SKU (new 11-28 on zen/go paid catalog ONLY — absent from free tier and zen/v1, so unusable as fallback); not probed
    'mimo-v2.6-flash-free': (0.0, 0.0, 0.0, 0.0),     # free Zen SKU (new 11-16; free sibling of mimo-v2.6-flash); probe 11-16: 429 FreeUsageLimitError
    'nemotron-3.5-lightning-free': (0.0, 0.0, 0.0, 0.0),  # free Zen SKU (long-standing preference-order #3, previously missing from GO_RATES); probe 11-16: 429 FreeUsageLimitError
    'll-alpha-free':    (0.0, 0.0, 0.0, 0.0),         # REMOVED from free tier/zen 2026-10-16 (6h lifespan); free tier + zen/v1 only, no paid sibling; was FreeTierError 403 outside OpenCode client — entry kept for historical rows
    'ox-alpha-free':    (0.0, 0.0, 0.0, 0.0),         # promo free
    'space-bunny-free': (0.0, 0.0, 0.0, 0.0),         # free Zen stealth model (docs/zen id 'space-bunny-free', base https://opencode.ai/zen/v1; free for limited time); kept for historical/Zen lanes
    'step-5-preview-free': (0.0, 0.0, 0.0, 0.0),      # free preview 10-08; gated 403 outside OpenCode; id RENAMED to paid 'step-5-preview' on the catalogs 2026-10-15
    'step-5-preview':   (1.00, 2.70, 0.10, 0.0),      # VERIFIED 2026-10-15 live opencode.ai/docs/go: $1.00 in / $2.70 out / $0.10 cache-read; no cache-write; "limited time" 4x promo; id 'step-5-preview' @ zen/go/v1 (graduated from free preview)
    'step-5':           (1.00, 2.70, 0.10, 0.0),      # GUESS ~ step-5-preview (2026-11-30: 'step-5-preview' left the catalog, 'step-5' appeared — same family graduation). Carries the verified 10-15 step-5-preview rates ($1.00 in / $2.70 out / $0.10 cache-read, no cache-write); official go.mdx raw URL returned HTTP 404 at pricing time, so re-verify when docs reachable
    'space-bunny':      (0.15, 0.60, 0.03, 0.0),      # PAID, live 2026-10-08 Go docs: $0.15 in / $0.60 out / $0.03 cache-read per M; $30/mo; 3130 req/5h; id 'space-bunny' @ zen/go/v1
    # --- added 2026-12-10: synced from deployed canonical; values verified against GET https://opencode.ai/inference/go/v1/models cost block ---
    'gemini-decision-1':      (0.10, 0.0, 0.0, 0.0),      # $0.10 in, output free (catalog 12-10)
    'gemini-decision-2':      (0.10, 0.0, 0.0, 0.0),      # VERIFIED 2026-12-16 via go/v1 models API cost block: $0.10 in, output free (sibling of gemini-decision-1)
    'gemini-embedding-2':     (0.20, 0.0, 0.0, 0.0),      # embedding: $0.20/1M in (catalog 12-10)
    'gpt-6-luna-decision':    (0.10, 0.0, 0.01, 0.125),   # <=272K tier: 0.10/-/0.01/0.125; >272K: 0.20/-/0.02/0.25 (catalog 12-10)
    'glm-5.4':                (1.40, 4.40, 0.26, 0.0),    # catalog 12-10 confirms prior guess 1.4/4.4/0.26
    'hy4-flash':              (0.07, 0.281, 0.003, 0.0),  # CORRECTED: deployed guess 0.25/0.75/0.0125 overstated 3.5x (catalog 12-10)
    'jev-1.14':               (0.042, 0.0, 0.0, 0.0),     # $0.042 in, output free (catalog 12-10)
    'minimax-m4':             (0.80, 3.10, 0.05, 0.0),    # CORRECTED: deployed guess 0.30/1.20/0.06 understated 2.6x (catalog 12-10)
    'muse-ember-1.1-free':    (0.0, 0.0, 0.0, 0.0),       # free SKU (catalog 12-10)
    'muse-ember-1.1':         (0.07, 0.35, 0.002, 0.0),   # VERIFIED 2026-12-16 via go/v1 models API cost block: $0.07 in / $0.35 out / $0.002 cache-read, no cache-write (paid sibling of muse-ember-1.1-free, appeared in zen/go 12-16)
    'qwen3-embedding-8b':     (0.01, 0.0, 0.0, 0.0),      # embedding: $0.01/1M in (catalog 12-10)
    'subq-savant-1.4-free':   (0.0, 0.0, 0.0, 0.0),       # free SKU (catalog 12-10)
    'text-embedding-3-small': (0.02, 0.0, 0.0, 0.0),      # embedding: $0.02/1M in (catalog 12-10)
    # --- DeepSeek: peak/off-peak blend (see DS_PEAK_TIERS for exact pairs) ---
    'deepseek-v4-flash':            (0.18125, 0.725, 0.003625, 0.0),  # $30/mo, 13000 req/5h
    'deepseek-v4.1-flash':          (0.18125, 0.725, 0.003625, 0.0),  # $80/mo, 34,670 req/5h — re-verified 2026-10-14 from opencode.ai/docs/go (base Go monthly limit $80); peak 01:00-04:00 & 06:00-10:00 UTC Mon-Fri, everything else off-peak
    'deepseek-v4.1-flash-fast':     (0.3624, 1.4496, 0.007248, 0.0),  # VERIFIED 2026-12-15 via go/v1 models API cost block: base 0.30/1.20/0.006 + 2x peak multiplier (same UTC windows as DeepSeek); 0.792/0.208 blend; $20/mo base Go tier (go-plus $80)
    'deepseek-flash':               (0.18125, 0.725, 0.003625, 0.0),  # GUESS ~ deepseek-v4-flash; legacy: absent from live catalog 2026-10-06, kept for historical rows
    'deepseek-v4-flash-vision-exp': (0.18125, 0.725, 0.003625, 0.0),  # $15/mo
    'deepseek-v4-pro':              (0.7975, 2.3925, 0.026583, 0.0),  # $15/mo, 1050 req/5h
}

# Exact DeepSeek tiers: model -> (off_peak, peak), each (input, output, cache_read).
DS_PEAK_TIERS = {
    'deepseek-v4-flash':            ((0.15, 0.60, 0.003), (0.30, 1.20, 0.006)),
    'deepseek-v4.1-flash':          ((0.15, 0.60, 0.003), (0.30, 1.20, 0.006)),
    'deepseek-v4.1-flash-fast':     ((0.30, 1.20, 0.006), (0.60, 2.40, 0.012)),  # VERIFIED go/v1 models API cost block 2026-12-15 (2x peak multiplier)
    'deepseek-v4-flash-vision-exp': ((0.15, 0.60, 0.003), (0.30, 1.20, 0.006)),
    'deepseek-v4-pro':              ((0.66, 1.98, 0.022), (1.32, 3.96, 0.044)),
}

# Per-model monthly usage limits (USD), verified 2026-10-06. NOTE: the old single
# pool ($12/5h, $30/7d, $60/30d) is no longer how Go works - each model has its own
# limit, split 20% / 5h, 50% / 7d, 100% / 30d. The bucket math below still uses the
# legacy pool line for continuity; the per-model read-out at the end uses THIS table.
# Go Plus ($40/mo, higher per-model limits) exists; these limits are the base Go $10/mo plan.
GO_MODEL_MONTHLY = {
    'glm-5.3-flash': 60, 'glm-5.3': 15, 'glm-5.2': 60,
    'glm-5.1': 60,  # legacy: absent from live catalog 2026-10-06, kept for historical rows
    'glm-5.4': 60,  # GUESS ~ glm-5.2 / glm-5.3-flash tier (added 2026-12-11)
    'kimi-k3': 15, 'kimi-k2.7-code': 60, 'kimi-k2.6': 60,
    'longcat-2.0': 60, 'mimo-v2.5': 60, 'mimo-v2.5-pro': 15, 'mimo-v2.6-flash': 60, 'mimo-v2.6-pro': 15,
    'longcat-2.5': 30,  # GUESS; conservative vs longcat-2.0 60, newer SKU (added 2026-12-11)
    'minimax-m3': 60, 'minimax-m2.7': 60,
    'minimax-m2.5': 60,  # legacy: absent from live catalog 2026-10-06, kept for historical rows
    'minimax-m4': 60,  # GUESS ~ minimax-m3 tier (added 2026-12-11)
    'muse-spark-1.3-contributor': 60, 'muse-spark-1.2-contributor': 60,
    'qwen3.8-max': 15, 'qwen3.8-flash': 30,
    'qwen4-max': 15,  # GUESS ~ qwen3.8-max (no docs cap row yet, added 2026-11-15)
    'qwen3.7-max': 30,  # legacy: absent from live catalog 2026-10-06, kept for historical rows
    'qwen3.7-plus': 60,  # live 2026-10-06
    'qwen3.6-plus': 60,  # legacy: absent from live catalog 2026-10-06, kept for historical rows
    'deepseek-v4.1-flash': 80, 'deepseek-v4.1-flash-fast': 20, 'deepseek-v4-pro': 15,  # flash-fast: live go/v1 models API 2026-12-15 (go: 20, go-plus: 80)
    'deepseek-v4-flash': 30, 'deepseek-v4-flash-vision-exp': 15,
    'hy4-preview': 30, 'hy4': 30, 'hy3': 60, 'grok-4.6': 15, 'grok-4.7': 15, 'gpt-5.6-luna': 15, 'gpt-6-luna': 15,  # hy4 = GUESS ~ hy4-preview
    'hy4-flash': 30,  # GUESS ~ hy4 / hy4-preview tier (added 2026-12-11)
    'space-bunny': 30,  # live 2026-10-08 Go: $30/mo (base Go), 3130 req/5h; Zen free 'space-bunny-free' has no monthly cap
    'claude-haiku-5-5': 15,  # live 2026-10-08: $15/mo (base Go), 3850 req/5h
    'gemini-4-argon': 30,  # 30d bucket $30-120 tier; conservative end (added 2026-12-11)
    'step-5': 30,  # GUESS (added 2026-12-11)
}
# Gateway model strings that actually route to the default model (config.yaml aliases).
MODEL_ALIASES = {
    'agent-main': 'deepseek-v4.1-flash',
    'default': 'deepseek-v4.1-flash',
    'pro': 'deepseek-v4-pro',
    'code': 'kimi-k2.7-code',
    'glm': 'glm-5.2',
    'max': 'qwen3.8-max',
}
G = []
unknown = set()
for span, cap, label in [(5 * 3600, 12.0, '5h'), (7 * DAY, 30.0, '7d'), (30 * DAY, 60.0, '30d')]:
    rows = conn.execute(
        "SELECT model, SUM(api_call_count), SUM(input_tokens), SUM(output_tokens), "
        "SUM(cache_read_tokens), SUM(cache_write_tokens) FROM session_model_usage "
        "WHERE billing_base_url LIKE '%opencode.ai/zen/go%' AND last_seen >= ? "
        "GROUP BY model", (NOW - span,)).fetchall()
    if not rows:
        continue
    cost = 0.0
    for model, c, i, o, r, w in rows:
        model = MODEL_ALIASES.get(model, model)
        rate = GO_RATES.get(model)
        if rate is None:
            unknown.add(model)
            rate = GO_RATES['deepseek-v4-flash']
        cost += (i or 0) / 1e6 * rate[0] + (o or 0) / 1e6 * rate[1] + (r or 0) / 1e6 * rate[2] + (w or 0) / 1e6 * rate[3]
    G.append(f'{label}: ${cost:.4f} of ${cap:.0f} ({cost / cap * 100:.1f}%)')
if unknown:
    print('⚠ Go meter: unknown models ' + ', '.join(sorted(unknown)) + ' — add to GO_RATES')
if G:
    print(f'Go quota: {" | ".join(G)}')


# Per-model read-out (read-only; changes no routing). The pool line above divides by
# the legacy $12/$30/$60 shared bucket, which flatters any lane that is actually near
# its own ceiling - each Go model has its own limit (20% / 5h, 50% / 7d, 100% / 30d).
def _pm_costs(span):
    out = {}
    rows = conn.execute(
        "SELECT model, SUM(api_call_count), SUM(input_tokens), SUM(output_tokens), "
        "SUM(cache_read_tokens), SUM(cache_write_tokens) FROM session_model_usage "
        "WHERE billing_base_url LIKE '%opencode.ai/zen/go%' AND last_seen >= ? "
        "GROUP BY model", (NOW - span,)).fetchall()
    for model, c, i, o, r, w in rows:
        m = MODEL_ALIASES.get(model, model)
        rate = GO_RATES.get(m) or GO_RATES['deepseek-v4-flash']
        out[m] = out.get(m, 0.0) + (i or 0) / 1e6 * rate[0] \
            + (o or 0) / 1e6 * rate[1] + (r or 0) / 1e6 * rate[2] \
            + (w or 0) / 1e6 * rate[3]
    return out


_c30, _c7, _c5 = _pm_costs(30 * DAY), _pm_costs(7 * DAY), _pm_costs(5 * 3600)
lanes = []
_uncapped = []
for model, cost in _c30.items():
    cap = GO_MODEL_MONTHLY.get(model)
    if not cap:
        _uncapped.append(model)
        continue
    p5 = _c5.get(model, 0.0) / (cap * 0.20) * 100
    p7 = _c7.get(model, 0.0) / (cap * 0.50) * 100
    p30 = cost / cap * 100
    lanes.append((max(p5, p7, p30), model, cost, cap, p5, p7, p30))
if lanes:
    lanes.sort(key=lambda L: -L[0])
    print('Per-model 30d: ' + ' | '.join(
        f'{m} ${c:.2f}/{cap:.0f} ({p30:.1f}%)' for _, m, c, cap, _, _, p30 in lanes))
    worst, m, cost, cap, p5, p7, p30 = lanes[0]
    flag = '🔴' if worst >= 80 else ('⚠️' if worst >= 50 else '·')
    print(f'{flag} nearest ceiling: {m} — 5h {p5:.1f}% | 7d {p7:.1f}% | 30d {p30:.1f}% '
          f'(cap ${cap:.0f}/mo)')
if _uncapped:
    print('⚠ no monthly cap known (add to GO_MODEL_MONTHLY): ' + ', '.join(sorted(_uncapped)))
conn.close()
