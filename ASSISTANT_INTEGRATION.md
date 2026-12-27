# Add Assistant guidance to a mod

Ship one guide with the mod's server. The Launcher can look it up when someone asks
about the mod. If the mod has its own chat, its server can also include the guide
automatically in every web or in-game conversation.

| Where the player asks | How the Assistant gets context |
|---|---|
| Launcher | Core supplies shared rules. The Assistant looks up the relevant installed guide on demand and can reuse it while it remains current. |
| Mod web page | The server supplies the guide and interface rules, then identifies the current page and save with the question. |
| In game through the mod server | The same server supplies the guide and marks the question as in game. It can request a short spoken reply and enforce game-only actions. |

## 1. Ship the guide

Put `ASSISTANT_GUIDE.md` at the **installed server root**. If packaging strips
`server/`, ship `server/ASSISTANT_GUIDE.md` as `ASSISTANT_GUIDE.md` at the top of
the server archive. Include it in both fresh installs and updates. Use a regular
UTF-8 file with no symlinks in its path. Keep it under 16 KiB to leave room for
interface rules.

Start with this outline. Replace the bracketed text with facts about the mod.

```md
# [Mod name]

The registered ID is [id]. This mod handles [scope]. Distinguish it from [similar mod or legacy version].

## Find the right data
- [Which settings are global, per save or per character?]
- [Where can the Assistant read the current value and identify the active save?]

## [A common player request]
- Check [current state] using [page, route or tool].
- In [supported interface], use [action] and verify [observable result].
- If [prerequisite] is missing, [explain the next step or direct the player to the right interface].

## Troubleshooting
- For [symptom], check [diagnostic] before suggesting [fix].
```

Keep the guide independent of any player's installation. Leave out credentials,
private records, chat history and current settings. A guide describes a workflow.
It cannot grant permissions or make the mod's tools available in the Launcher.

**For Launcher support alone, stop here** and run the lookup checks below.
An already registered product or ready custom mod needs no new Core entry.
See [how Core finds guides and falls back to a README](ASSISTANT.md#mod-guides).

## 2. Give the mod's own chat automatic context

Installing the file alone does not add it to web or game prompts. Follow the
CHIM pattern when both interfaces send questions through the same mod server.

1. Use a registered [web client](ASSISTANT_API.md#web-operations) for the server.
   Configure its [tool callback](ASSISTANT_API.md#web-assistant) if it offers actions.
   A default chat-only client cannot register tools. Keep the token on the server.
2. Read the shipped guide and append stable interface rules. Specify how to answer
   on the web and in game, which actions each supports and how to handle a missing
   capability. Reserve room for those rules first. If the guide is missing, invalid
   or too large, keep the rules and omit the guide.
3. Send the combined text as `instructions` alongside the mod's `tools` in
   `POST /v1/client/tools` before the first turn. Post the manifest again when
   either changes. Core accepts 16,384 characters of instructions. CHIM uses a stricter
   16,384-byte budget including separators. Core adds its own shared rules.
4. Send changing facts with [each request](ASSISTANT_API.md#public-endpoints).
   CHIM prefixes the player's question with the interface, page when known and
   active playthrough ID when available. Keep those values out of the manifest.
   Changing the manifest starts a new model thread.
5. Enforce tool access in the server using the actual request source. For example,
   a player typing “in game” on a web page must not enable game actions. Read live
   values through the appropriate tools before reporting them.

For example, the same question can arrive as either of these messages.

```text
[Web page: settings; active playthrough 42] Which voice is selected?
[In game; active playthrough 42] Which voice is selected?
```

Both requests use the same product knowledge. The web reply can point to the
relevant setting. The spoken reply can give the voice name in one sentence.
Neither needs the player to repeat the mod name.

In the CHIM repository, compare `server/ASSISTANT_GUIDE.md` with
`server/managers/AssistantManager/AssistantRelay.php`. The relay builds the
manifest's guidance in `instructions()` and adds the page or game marker before sending
each question. Adapt those two steps to the new mod's own settings and save model.

## 3. Verify the integration

Run these read-only checks on a Core installation that supports guides.
Replace `example` with the registered mod ID.

```sh
ddistro guide --json
ddistro guide example --json
```

- **Launcher lookup.** Check the index for the ID and the second response for
  `data.source` equal to `ASSISTANT_GUIDE.md` and the expected text in `data.guide`.
  A source of `README.md` means fallback. Check the installed path, packaging,
  file size, encoding and permissions. An incomplete index cannot prove absence.
- **Automatic context.** In a test installation, inspect the outgoing manifest
  for the guide and both interface rules. Submit the same manifest twice and
  check that its revision stays the same. Change the guide and repost the manifest.
  Check that the revision advances.
- **Web and game.** Capture a test request from each interface without naming
  the mod. Check the page or game marker, save scope and allowed tools. Switch
  saves and confirm the next request uses the new ID without a manifest change.
- **Fallback.** In a disposable copy, try a missing or oversized guide. Confirm
  the mod still sends its interface rules and the Launcher reports a fallback
  or no readable guide. A successful Launcher lookup alone only tests discovery.
