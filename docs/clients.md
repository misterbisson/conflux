# Client requirements

What a client has to do to use a conflux mesh, and what it gets back. The
architecture behind this is in [design.md](design.md).

A plain OpenAI-compatible client works with no changes ([below](#a-client-that-does-none-of-this)).
A client that follows the recommendations here gets more of the mesh's
throughput, and results it can attribute exactly.

> **Status: implemented in Phase 1, for one Mac.** `conflux serve` and the
> app serve everything below except streaming. Header names may still change
> before the first release.

## The API

The gateway serves a subset of the OpenAI API on loopback, at
`http://127.0.0.1:8090/v1` by default:

| Endpoint | Purpose |
|---|---|
| `GET /health` | Whether the gateway is up. 200 even when no host is available. With the token, also the mesh's and each host's throughput, failures and idle time; `utilization`, busy slot-seconds over offered ones in the last ten minutes, 0 to 1; the mesh's `wait_seconds`, how long requests waited for a slot, and each host's `request_seconds`, how long they took, each as `p50`, `p95` and `count` over the last ten minutes; `declined`, for the mesh and each host, the requests a model refused that another might take, as `content`, `length` and `unsupported` counts and the `seconds` they took, and the mesh's `rerouted`, how many of those another host then answered; each host's `rejoined`, the times it left and came back, keeping its counts; each host's `last_failure`, once a request has failed on it: the `reason`, `at` (ISO 8601, UTC) and `seconds_ago`; each host's `hardware`: `chip`, `performance_cores`, `efficiency_cores`, `gpu_cores`, `memory_bytes` and `model_identifier`, whichever it reported ([design.md](design.md#monitoring)); each host's `pace`, once it has completed a request with timings: `seconds_per_1k_prompt_tokens`, `seconds_per_1k_written_tokens`, `tokens_per_image`, `template_tokens`, `written_tokens` and `overhead_seconds`, whichever are known ([design.md](design.md#deadlines)); and each paid host's `spend`: its endpoint's name, `requests_per_minute` and `requests_per_day`, and `today`, since local midnight (`since`, ISO 8601 with the offset): `requests`, `prompt_tokens`, `completion_tokens`, `service_tiers`, requests by the tier each answer named, and `without_usage`, requests whose answer named no tokens or that never came back. An endpoint's models share its limits, so each shows the same ([design.md](design.md#spend)). Nothing that identifies a device |
| `GET /v1/models` | Every model currently served in the mesh, plus aliases, and in `groups`, `any` and each tag served with the models it reaches and what all of them guarantee ([What `any` will promise](#what-any-will-promise)). Each model's `conflux` object has its `capabilities`, `max_image_dimension`, `context_tokens` per slot, `content_filter`, true when the model declines some content, its `tags`, `answers`, `any`, `asked` or `backstop`, and `only_when_asked`, true for `asked` and `backstop` alike ([Ask for what the work needs](#ask-for-what-the-work-needs), [What `any` will promise](#what-any-will-promise)), `paid`, true for a model on a paid endpoint, and `remote`, true for one off the owner's devices ([Paid models](#paid-models)) |
| `POST /v1/chat/completions` | One request, including image input |

Requests and responses follow the OpenAI schema, including `response_format`
for structured output ([Ask for a schema](#ask-for-a-schema)) and image parts
as `data:` URLs.

**Streaming (`"stream": true`) isn't supported yet**, and is refused with
`400` and code `stream_unsupported`. Throughput workloads don't need it, and
retrying or moving a request to another host only works cleanly while
nothing has been sent back yet.

## Requirements

### Send a token

```
Authorization: Bearer <token>
```

The gateway issues tokens: `conflux token` prints the current one, and
`conflux token --rotate` replaces it. It's kept in a file only the user can
read. Tokenless loopback access is an opt-in setting (`--no-token`, or
"Require the token" off in the app), so clients that can't send a token yet
still work. Clients should support a token from the start.

### Pair, for an app on the same Mac

An app can't read the owner's token: the app keeps it in its container. So
an app on the Mac asks for a token of its own, once, by opening a URL:

```
conflux://pair?reply=<a URL your app handles, percent-encoded>
```

For example `conflux://pair?reply=example-client%3A%2F%2Fconflux`. Opening it
launches conflux if it isn't running.

- **The person is asked**, the first time: conflux comes to the front with
  "Let *your app* use your models?", your app's icon, its bundle ID, and its
  Team ID, or that it has none.
- **conflux answers by opening the reply URL**, with `token` and `endpoint`
  added to its query and its other items kept:
  `example-client://conflux?token=cfx_…&endpoint=http%3A%2F%2F127.0.0.1%3A8090%2Fv1`.
  If the person says no, the reply carries `error=declined` instead.
- **Your app is known by its code signature**: the identifier it's signed
  with, its bundle ID, and its Team ID, not by anything in the URL. The reply
  is opened only in the app that handles the reply URL, which has to be the
  app that asked. A request that doesn't add up gets no reply at all: one
  from an app with no valid signature, one where the asking app isn't the one
  the reply would open in, or one whose reply would open in a web browser.
  Replies never go to web, file or mail URLs.
- **Your app has to be in `/Applications`** to pair. conflux runs in the App
  Sandbox, which lets it read other apps' signatures there and in the
  system's folders, but not in a home folder. So a development build run
  from Xcode's DerivedData, or an app in `~/Applications` or Downloads, can't
  pair: copy it to `/Applications` first.
- **Keep the token in your keychain**, with the endpoint. Send it as the
  owner's would be sent.
- **Pair again whenever you need to.** An app already paired is answered at
  once, without asking and without conflux coming to the front, with the
  same token and the gateway's current address. So pair again when the token
  is lost, when nothing answers at the endpoint (the port may have changed),
  or after a `401` (the owner may have revoked your app, and then they're
  asked again).
- **Allowing an app starts conflux** if it's stopped and can start. After
  that, conflux serves at launch if it was serving when it quit, so your app
  can launch it in the background, by bundle ID `com.caseybisson.conflux`
  with activation off, and find the gateway up. One the owner stopped stays
  stopped: tell the person to open conflux.

The owner sees each paired app in conflux's window, under **Gateway**, in
**Apps**, with when it last sent a request, and can revoke it there.

Once paired, [follow the gateway](#follow-the-gateway-for-an-app-on-the-same-mac)
rather than asking it again and again.

### Own your work

conflux doesn't keep a durable queue. The client keeps track of what still needs
doing, what's done, and what to retry. A request may fail, and in rare cases it
may run twice. The client records a result once, keyed by its own request ID.

### Record which model answered, per response

Read `model` and `system_fingerprint` from **every response**. Don't use a value
remembered from `/v1/models`, whose first entries are aliases, not models. A
mesh serves several models at once, and with an alias or preference list,
consecutive requests can be answered by different models.

A refusal names its model too. When a model refuses a request, the `400`
carries `model` and `system_fingerprint` beside `error`, naming the model that
refused. If several refused it in turn, that's the last of them. Errors from
the gateway itself, such as `429` and `503`, name no model, because none ran.

When models declined a request before the one the response names, and the
gateway sent it on, the response says which in `Conflux-Declined`, in the
order they declined, each once:

```
Conflux-Declined: afm-3-core
```

A response without it was answered, or refused, by the first model that
tried.

| Field | Contents |
|---|---|
| `model` | The artifact that ran, for example a model name with its quantization |
| `system_fingerprint` | Runtime, runtime version and artifact hash |

Results are not bit-for-bit reproducible, even at temperature 0. Batch size and
hardware change the arithmetic. These two fields tell you exactly what produced
a result, not that a re-run will match it.

## Recommendations

### Send a deadline

```
Conflux-Timeout: 115
```

Seconds the client is still willing to wait, usually a little less than its own
HTTP timeout. The gateway **always answers within that time**: with a result,
with `429`, or with `503`. It never sends a request to a host whose expected
finish would pass the deadline. Expected for that request: by its size, the
text, images and `max_tokens` it sends, once the gateway has timed the host
([design.md](design.md#deadlines)). So a slow, capable model can take a short
request with a tight deadline and be passed over for a long one. Set
`max_tokens` near what you expect back: the gateway counts the fewer of it
and what the host usually writes.

It follows that a client timeout means the gateway itself is stuck, not that
the mesh is busy. Many clients treat repeated timeouts as a dead server and
back off for minutes. With a deadline, that backoff only triggers when it
should.

Without the header, the gateway uses a conservative default wait (about 30
seconds), then answers `429`.

### Honor `Retry-After`

`429` and `503` responses carry `Retry-After` in seconds, estimated from when
the gateway expects a slot to free up. It is usually short. Waiting exactly that
long, rather than a fixed pause, keeps slots from sitting idle between retries.

### Send a request ID

```
Idempotency-Key: <stable id for this unit of work>
```

Stable across retries of the same work. The gateway uses it to:

- return the original result when a client retries something that already
  finished;
- run extra copies of a slow request on other hosts and return exactly one
  answer. The gateway does this at the tail of a batch, when nothing is
  waiting, and with or without a key the client gets one answer per
  request. With a key, a retry gets that same answer.

### Follow the gateway, for an app on the same Mac

The conflux app posts a distributed notification,
`com.caseybisson.conflux.gateway.changed`, when its gateway changes:

- it starts listening, including when conflux launches and serves again;
  stops; moves to another port; or conflux quits;
- the owner drains, pauses or resumes it;
- a Mac joins the mesh or leaves it, a host serves another model, or its
  owner changes the model's tags or holds it back;
- the slots a host can fill now change, which they do under memory pressure
  and heat, and as a model loads;
- an app is paired or revoked, or the owner turns "Require the token" on or
  off, which they can do only while the gateway is stopped.

Not when a request starts or finishes. At most one notice a second: a change
within a second of the last notice waits until the second is up, so a burst
of changes posts one, and a notice comes within about two seconds of the
change. The command line's `conflux serve` posts none.

The notice carries nothing, and anyone can post one. Take it as a reason to
look, not as news: read `/health` and `/v1/models` again, with your token.
That's also how your app learns it's been revoked without sending a request:
`/v1/models` answers `401`. `/health` doesn't: it answers anyone whether the
gateway is up, so to a token it doesn't take it answers `200` with only
`status`, and no `mesh` or `hosts`. A sandboxed app can watch for it:

```swift
DistributedNotificationCenter.default().addObserver(
    forName: Notification.Name("com.caseybisson.conflux.gateway.changed"),
    object: nil, queue: .main) { _ in
    // Read /health and /v1/models again.
}
```

So an app that launches conflux in the background can wait for the notice
that the gateway is up, rather than trying the port until it answers. Read
`/health` first: if conflux was already running and serving, nothing
changes and no notice comes. And if none comes within a few seconds of a
launch, conflux didn't serve: its owner stopped it.

### Size concurrency from the slots

Run as many requests at once as the mesh has slots for the models you ask
for, plus one for each host on another device. Fewer leaves slots idle. More
costs little: the gateway holds what hosts can't take yet, inside each
request's deadline, and answers `429` for the rest.

The slots are in `/health`, read with the token. Each host's `capacity` is
how many requests the gateway can send it now, and its `model` is the model
it serves. Add up `capacity` over the hosts serving what you ask for:

- for a model by its ID, the hosts whose `model` is that ID;
- for `any`, every host whose model `/v1/models` lists with `answers` set to
  `any`;
- for another alias, the hosts whose model `/v1/models` lists with what the
  alias needs: `vision` in its `capabilities`, `content_filter` false, enough
  `context_tokens`, or the tags it names. Leave out models whose `answers`
  is `asked` unless you name one of their tags, and those whose `answers`
  is `backstop` unless you name them: they take a request only when no
  other host can.

The one more for each host on another device is because a fast host there
takes a request ahead of a free slot, so its next input has already crossed
the network when a slot frees
([design.md](design.md#hosts-pull-the-gateway-holds-a-short-queue)).

The count moves. Macs join the mesh and leave it, memory pressure and heat
take slots away and give them back, a host has none while its model loads,
and its owner pausing or draining it takes all of them. So read it again:

- an app on the same Mac, when
  [the notice](#follow-the-gateway-for-an-app-on-the-same-mac) comes;
- any other client every 30 seconds or so, and after a `429`.

When the count drops, let the requests already running finish rather than
cancelling them: the gateway finds them another host or holds them. When it
reaches none, send nothing new until it rises again or a `Retry-After`
passes.

The count is a ceiling, not a promise. Other clients, and other Macs'
gateways, send to the same hosts, and the gateway still decides what goes
first. A client that can't follow the count, because it has no token or sets
its concurrency once, keeps a fixed concurrency **at or above the mesh's peak
slot count**, not tuned to one server.

### Choose models deliberately

Set `model` to one of:

| Value | Eligible hosts |
|---|---|
| An exact artifact ID from `/v1/models` | Only hosts serving that artifact |
| `any` | Any host |
| `any-unfiltered` | Any host whose model has no `content_filter` |
| `any-vision` | Any host whose model reads images |
| `any-vision-unfiltered` | Any host whose model reads images and has no `content_filter` |
| `apple-on-device` | Any host serving Apple's on-device model, whichever one its device runs |

Apple's on-device model isn't the same on every device. Apple's most capable
chips run AFM 3 Core Advanced, and others AFM 3 Core, so a host serves it
under the name of the one it runs, `afm-3-core-advanced` or `afm-3-core`,
and responses name that. `apple-on-device` reaches either. Name one of them
to reach only the devices that run it. A peer running a conflux from before
the models were told apart serves it as `apple-on-device`, which the alias
reaches too, and its responses name it that way.

To accept a list of models in order of preference:

```
Conflux-Models: model-a, model-b, model-c
```

The gateway takes the first model in the list that has a free slot. conflux
never ranks models itself. Whatever ran is in the response. A paid model,
from an API the mesh's owner pays for, answers as its owner set it, a
backstop by default ([Paid models](#paid-models)).

Some models refuse requests that others take. Apple's on-device model
declines some content, and takes only short requests. When a model refuses
that way, the gateway tries another host serving a model the request
accepts, so accepting more than one model avoids the refusal. With nowhere
else to go, the client gets `400` with `error.code` set to `content_filter`
or `context_length_exceeded`, as OpenAI's API names them, and `model` naming
the model that refused. A refusal that went elsewhere still took its time,
so the response names the models that declined in `Conflux-Declined`, and
`/health` counts them, as `declined` and `rerouted`. A client that sees the
same model decline the same kind of request again and again saves that time
by leaving the model out of what that kind of request accepts. `/v1/models`
marks the models that decline content with `content_filter: true`, and
`any-unfiltered` and `any-vision-unfiltered` leave them out. Each is listed
only while a model it accepts is served.

### Ask for what the work needs

Rather than naming models, a request can name what its work needs, joined
with `+`:

```
model: any+image-description
model: any+editorial+context-32k
Conflux-Models: any+image-description, any-vision
```

Each term narrows what's eligible, in any order:

| Term | Eligible hosts |
|---|---|
| `vision` | The model reads images |
| `unfiltered` | The model declines no content |
| `context-<N>k` | At least N × 1,024 tokens of context per slot, such as `context-32k` |
| A tag | The mesh's owner trusts the model with that work |

The four aliases stay, as other spellings: `any-vision` is `any+vision`, and
`any-vision-unfiltered` is `any+vision+unfiltered`. In `Conflux-Models`,
commas still separate choices in order of preference, and `+` joins what
one choice needs.

**Tags are the owner's judgement**, set on each model in the app
([running.md](running.md#which-requests-reach-a-model)). conflux
can't tell from a model's files whether it writes well, or chooses well
among hundreds of items, so the person who runs the mesh says so. These tags
mean the same in every mesh:

| Tag | The model can be trusted to |
|---|---|
| `image-description` | Say accurately what an image shows, in plain words: subjects, actions, arrangement, faces, text |
| `image-critique` | Judge how an image works, not only what's in it: composition, light, mood, and which of several is strongest |
| `editorial` | Choose, order and cut among many items toward a goal, and say why |
| `writing` | Write prose with a voice, for people to read |
| `reasoning` | Work through multi-step problems, plans and analysis |
| `code` | Write and review code |
| `tools` | Choose and call tools reliably |

Asking for an image tag implies `vision`. An owner can add tags of their
own, which mean what they say in that mesh only, so a client written for
many meshes sticks to the ones above. Ask for the work, not for a size: a
request that sends a few hundred descriptions and asks for a sequence needs
`editorial` and the context to hold them, even with no image in it.

**Some models answer only when asked for.** An owner can hold back a slow,
capable model, so `any`, `any-vision` and requests for facts alone, such as
`any+context-32k`, never reach it. It answers its exact ID, and requests
naming one of its tags. So send ordinary work to `any` or `any-vision`, and
name a tag only for the requests that need it. An owner can also make a
model a backstop, which answers what it meets only when no other model can
take it ([What `any` will promise](#what-any-will-promise)). To prefer a
quick model and fall back on a capable one:

```
Conflux-Models: any-vision, any+image-critique
```

**`/v1/models` shows each model's `tags`**, `answers`, `only_when_asked` and
`context_tokens`, in its `conflux` object, and lists `any+<tag>` for each tag
a served model carries. A peer running a conflux from before tags shows
none, holds nothing back, and gives no `context_tokens`, so no
`context-<N>k` request reaches it.
A request whose terms no served model meets is treated as one naming a
model no host serves. To [size concurrency](#size-concurrency-from-the-slots)
for one, count the hosts whose model `/v1/models` lists with every term.

Speed isn't a term. It depends on the host and on the request's size, so the
gateway measures it, and your deadline already says how long the work can
take ([Send a deadline](#send-a-deadline)).

### What `any` will promise

> **Status: partly built** ([design.md](design.md#what-any-promises)).
> Reading what a request needs is built, and so are backstops,
> `Conflux-Backstop`, `local` and groups. Every name that works today
> keeps working.

- **Names starting `any` float.** What answers them changes as the mesh's
  models do. Record `model` from every response, and name an exact ID only
  when you need that model and no other.
- **The owner decides which models answer `any`**, and which answer only
  as a backstop, *built*, as paid remote endpoints do by default: when no other model your
  request accepts can take it in time, because every other one declined it
  or is too busy for your deadline, or none is serving. Without a deadline,
  being busy never sends your request to a backstop: it waits, as now.
  Accepting a model that isn't a backstop anywhere in `Conflux-Models` puts
  it ahead of every backstop. Naming a backstop's exact ID reaches it directly.
- **An answer from a backstop says so**, *built*, in `Conflux-Backstop`:
  `declined`, `deadline` or `unavailable`, for why it went there. An answer
  to a request that named the backstop has none. `/v1/models` says how each
  model answers, in `answers`.
- **Ask for `any+local`** when the work mustn't leave the owner's devices,
  such as personal photographs, or mustn't cost money. *Built.* `local`
  narrows like any other term, and means the same whether or not the mesh
  has a remote endpoint yet. When the mesh's models decline the request,
  you get their refusal, never a paid model's answer.
- **The gateway reads what your request needs.** *Built.* An image needs a
  model that reads images, `tools` one that takes them, a schema a host that
  enforces every keyword in it, and a prompt clearly too long for a model's
  context leaves that model out. This narrows an exact ID too. When nothing
  served meets them, you get `400` with `error.code` set to
  `unsupported_by_model` at once, naming what nothing served, instead of a
  refusal after a wait.
- **Check a group before relying on it.** *Built.* `/v1/models` lists
  `any` and each `any+<tag>` in `groups`, beside the models in `data`, with
  the members a request naming it reaches, which of them are backstops,
  whether any costs money, and what all of them guarantee, on every host
  it's reached on. A model that's out of service for now, such as a paid
  one at its rate, stays in its groups, so a group doesn't promise more for
  a minute. A group is listed while a host serving a model it reaches is in
  the mesh:

  ```json
  {
    "id": "any+editorial",
    "tag": "editorial",
    "members": ["big", "openrouter/large"],
    "backstops": ["openrouter/large"],
    "paid": true,
    "guarantees": {
      "vision": false,
      "tools": true,
      "unenforced": ["pattern"],
      "unfiltered": true,
      "local": false,
      "context_tokens": 32768
    }
  }
  ```

  Each guarantee holds for every member, backstops included: `vision`,
  every one reads images; `tools`, every one takes them; `unenforced`, the
  `response_format` schema keywords some member can't enforce; `unfiltered`,
  none declines content; `local`, none is a remote endpoint; and
  `context_tokens`, the smallest context per slot, left out when a member
  doesn't say. A request that needs no more than its group guarantees can
  go to any member: the gateway leaves none out for what it sends.

### Paid models

> **Status: partly built** ([design.md](design.md#paid-endpoints)). Paid
> models answer as their owner sets them, a backstop by default, with
> `Conflux-Backstop`, `any+local` keeps a request off them, on the
> owner's other devices' gateways too when the owner shares an endpoint
> with them, and each group says whether it holds one. Each paid host's
> limits and the day's requests and tokens are in `/health`.

The mesh's owner can add a paid, OpenAI-compatible API, such as Amazon
Bedrock or OpenRouter, and decides how each of its models answers, as for
any model ([What `any` will promise](#what-any-will-promise)). By default a
paid model is a backstop: a request your terms reach goes to it only when
no other model they accept can take it in time, and a request without a
deadline waits for the mesh's models rather than going to it for being
busy. The owner can instead let one answer `any` and its tags as the mesh's
models do, or only its tags. Naming its exact ID reaches it directly,
whatever its setting. `/v1/models` says which, in `answers`. The owner also
sets how many requests a minute, and a day, each endpoint takes.

**A paid model sends the request off the owner's devices**, to the service
the owner chose, and it costs money. Ask for `any+local` when either
matters. `/v1/models` marks paid models `paid: true`, and their IDs start
with the endpoint's name, such as `bedrock/` or `openrouter/`. Each group
in `groups` says whether it holds one, in `paid`.

**What comes back:**

- `model` names the paid model, and `system_fingerprint` starts `remote:`.
  It's what the provider says, which conflux can't check, so record it as
  that.
- `Conflux-Backstop` says why the request went to a backstop: `declined`,
  `deadline` or `unavailable`.
- `Conflux-Declined` names the models that declined first, as for any
  answer.
- When a paid model refuses too, the `400` names it, like any refusal.
- When an endpoint has used its requests for the minute, or for the day,
  and nothing else can answer in time, the response is `429` with
  `Retry-After`, as for a busy mesh.

**A refusal written as an answer doesn't go to a backstop.** A model that
answers "I can't help with that", or "no" to everything, in an ordinary
response, has answered as far as the gateway can tell. If your client can
recognise a refusal in an answer, send the request again with the paid
model's exact ID.

### Ask for a schema

A client that parses the answer should send its JSON Schema as
`response_format`, `{"type": "json_schema", "json_schema": {"schema": …}}`.
Hosts then constrain the model to the schema as it writes, so the answer
parses and matches, whatever the model's size: llama.cpp's hosts with a
grammar, and Apple's model with its guided generation.
Asked in words alone, a small model writes JSON of its own shape, or doesn't
stop. `{"type": "json_object"}` asks for any JSON object.

- **List what you need in `required`.** A property that isn't listed is
  optional, and the model may leave it out. Small models often leave out
  every one: asked for an object with nothing required, Gemma 3 4B answers
  `{}`, with `llama-server` too. `"strict": true` doesn't change that:
  conflux, like llama.cpp, ignores it.
- **Don't stop on what JSON contains.** A `stop` string still cuts the
  answer, so `"\n"` or `"}"` leaves JSON that doesn't parse.
- **Give it room.** A constrained answer can still run out of `max_tokens`,
  with `finish_reason` set to `length`, and then it isn't complete JSON.
- **Order the properties.** The model writes them in the schema's order,
  required ones first, so put what it should work out before what depends on
  it.
- **Use what's enforced:** `type`, `properties`, `required`,
  `additionalProperties`, `items`, `prefixItems`, `minItems`, `maxItems`,
  `minLength`, `maxLength`, `enum`, `const`, `anyOf`, `oneOf`, `allOf`,
  `$ref` within the schema, an integer's `minimum` and `maximum`, and the
  `date`, `time`, `date-time` and `uuid` formats. A number's bounds and other
  formats are left to the model, as llama.cpp leaves them.
- **`pattern` needs `llama-server`.** Hosts in the app don't enforce it yet,
  and neither does Apple's model, so the gateway sends a schema with
  `pattern` only to a host that does, such as one running
  `conflux serve --runtime llama-server`. With none serving a model the
  request accepts, it answers `400` with `error.code` set to
  `unsupported_by_model` at once.
- **Apple's model enforces less.** It takes objects with their properties
  listed, `required`, `items`, `minItems`, `maxItems`, `enum`, a string,
  integer or null `const`, `anyOf`, `oneOf`, a list of types, `$ref` within
  the schema, and an integer's `minimum` and `maximum`, and it shows each
  property's `description` to the model. The gateway sends it no schema
  that uses a string's `pattern`, `minLength`, `maxLength` or one of the
  formats above, `allOf` or `prefixItems`, and it declines a schema that refers to itself,
  and an object, or any value, whose shape the schema leaves open,
  `{"type": "json_object"}` included, with `400` and `error.code` set to
  `unsupported_by_model`, so the gateway tries another host. A schema with only what it takes can be answered by Apple's
  model as well as by llama.cpp's hosts.

### Send images at the size the model needs

Each model's entry in `/v1/models` includes the largest image dimension it
uses. Images larger than that cost transfer time and give no benefit. Image
resolution is also the main factor in how long a vision model spends reading
an image. Some models read small images badly, and their hosts enlarge them,
so a smaller image saves time only with a model that handles it
([measurements.md](measurements.md)).

## Status codes

| Status | Meaning | Client action |
|---|---|---|
| `200` | Result | Record it, with `model` and `system_fingerprint` |
| `400` | Malformed request, or the model refused it. With `error.code` set to `unsupported_by_model` and no `model`, no served model the request accepts can take what it sends, such as an image or `tools` | Fix the request, or accept other models. Retrying the same won't help. `model` names the model that refused. |
| `401` | Missing or wrong token | Fix configuration |
| `404` | No host has served a model this request accepts since the gateway started | Check the model ID, or widen the accepted models |
| `429` | Mesh busy: no slot in time | Retry after `Retry-After` |
| `503` | Hosts failed and the deadline ran out, or every host for an accepted model is offline. With `error.code` set to `draining`, the gateway's owner is taking it out of service: it finishes what it has and takes nothing new until they resume it | Retry after `Retry-After`. For `draining`, a client that knows another gateway can use that one |
| `500` | The gateway itself failed | Treat as a broken server |

A failing host never shows up as `500`. The gateway retries on another host, or
answers `503`. When a host's model fails a request and no other host can take
it, that host gets one more try before the gateway answers `503`: some
runtimes, Apple's model among them, now and then fail a request they run the
next time. `500` means the gateway itself is at fault.

## A client that does none of this

A stock OpenAI-compatible client, with no token support, no deadline header and
no request ID:

- works, if tokenless loopback access is allowed;
- gets `429` with `Retry-After` after the default wait (the official OpenAI
  SDKs retry those on their own);
- gets results whose `model` is accurate per response, whether or not it
  records them;
- can't benefit from duplicate suppression, so a retry after a timeout may run
  the request twice.
