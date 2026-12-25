# keyhook_chain — shared front-panel key-hook dispatcher

The FT-891 MAIN firmware processes the front-panel keypad through one routine that
begins at **0xCE82** with `jsr @0xD014` (debounce) immediately followed by
`jsr @0xD0BC` (edge/keycode) at 0xCE86, after which the dispatcher continues at
0xCE8A. A patch that wants to react to key presses detours 0xCE82 to its own code.

Only one patch can own that single detour, so two key-using patches (for example
[`bandupdown`](../bandupdown/) and the on-radio EQ panel in [`eq`](../eq/)) would
otherwise collide. This patch resolves that: it installs a tiny **chain head** that
owns 0xCE82 and lets up to **three** cooperating patches each run their own key logic
on every scan.

## How it works

`0xCE82` is redirected to the head at **0x2F480**. The head:

1. replays `jsr 0xD014; jsr 0xD0BC` **once** (so the key state is scanned exactly
   as stock does);
2. pre-clears three suppress flags, `SUP_PEQ` (0xFF8F05), `SUP_BU` (0xFF8F06) and
   `SUP_EQ` (0xFF8F07), to 0;
3. reads a 3-slot pointer table at **0x2F7F0** (slot 0) / **0x2F7F4** (slot 1) /
   **0x2F7F8** (slot 2). Each slot holds the 32-bit address of a registered handler,
   or `0xFFFFFFFF` (erased) if unused. For each non-empty slot it `jsr`s the handler;
4. after the handlers have run, if **any** flag is non-zero it returns up one
   level (stock key processing is skipped for this scan); otherwise it falls through
   to `jmp @0xCE8A` and stock processing continues.

### Handler contract

A handler is a plain subroutine ending in `rts`. It must **not** replay
`0xD014`/`0xD0BC` (the head already did). To make stock skip this scan it sets its
own flag byte to 1 (slot 0 → `SUP_BU`, slot 1 → `SUP_EQ`, slot 2 → `SUP_PEQ`); to let stock run it
leaves the flag at 0 (the head pre-cleared it). A feature patch "registers" by
writing its handler address into its table slot as an in-place edit; the head patch
leaves all slots erased, so **with no handler registered it is a transparent
passthrough** and the radio behaves exactly like stock.

This keeps OR semantics ("suppress stock if either handler wants to") and guarantees
every registered handler observes every key scan.

## Resources

| What | Where |
| --- | --- |
| chain head | 0x2F480 (118 B) |
| handler table | 0x2F7F0 (slot 0), 0x2F7F4 (slot 1), 0x2F7F8 (slot 2) |
| suppress flags | RAM 0xFF8F05 (`SUP_PEQ`), 0xFF8F06 (`SUP_BU`), 0xFF8F07 (`SUP_EQ`) |
| hook | 0xCE82 `jsr 0xD014` → `jmp 0x2F480` (0xCE86 left dead) |

## Verify

```
./verify.sh
```

Rebuilds the head from `keyhook_chain.s` and confirms it is byte-for-byte the cave
region in `../../patches/ft891_keyhook_chain.patch.json`, and that the only
below-cave edit is the 0xCE82 redirect. No Yaesu firmware is needed to build or
verify — only to *apply* the patch, which you do against your own official image.
