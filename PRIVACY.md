# Privacy contract

Schema version 3 permits ten record types: aggregated usage totals, model-load
results, setup milestones, sanitized crash frames, a daily summary of
special-term counts, daily summaries of typing, performance, and settings, a
replay score, and model download results. Every field is defined in
`Collector/schema.py`; the collector rejects every unknown field instead of
attempting to clean it. Versioned examples live in `Contract/Fixtures` (and
`Contract/Fixtures/v1` and `v2` for earlier releases) and are exercised by
both client and collector tests. [Schema v3](Contract/schema-v3.md) lists what
each record holds.

The special-term summary contains only integers: how many terms and
suggestions there are, how many fall in fixed length, syllable, key-form, and
example buckets, and how often terms were suggested, accepted, dismissed,
added, edited, deleted, typed, and already right. It never contains a term,
the keys typed for it, an example sentence, or a hash of any of them.

The daily typing, performance, and settings summaries and the replay score
contain only integers and a few fields with fixed cases (the chip tier, the
region set in System Settings). They count lines, characters by class, keys,
corrections and their kinds, timings in fixed buckets, and settings as on or
off. An app is one of a fixed list of 52 well-known app IDs, and every other
app is `other`. The replay score is counted on the Mac from lines the user
typed before; the lines never leave it. None of these records contains text
the user typed, Pinyin, a conversion, a file name, a window title, a bundle
identifier, or a hash of any of them.

These records are sent only once the user has accepted the notice that
describes them (notice 2). Someone who opted in under the earlier notice keeps
sending what it described, and nothing more, until they accept it.

Uploads contain a random installation UUID and an installation-scoped Ed25519
public key. They do not contain an account identifier. Crash records contain
image UUIDs and offsets only, not memory, local paths, exception text, or user
content.

Sharing is on by default: Setup offers it ticked, and the user can untick it
there or turn it off at any time. The installation identifier is created only
once the user continues past Setup's privacy page with sharing ticked, or turns
it on in Settings; nothing is sent unless the host's public runtime
configuration is enabled as well. Turning sharing off removes the local
identifier, signing key, and queued reports. Production records expire within
30 days. The daily summaries and the replay score are also kept for up to 13
months with the installation ID, key ID, batch ID, and send and receive times
removed.

For privacy questions, contact johnbean393@gmail.com.
