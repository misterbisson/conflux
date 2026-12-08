# Design

conflux turns the Apple Silicon devices one person already owns into a
**personal inference mesh**. Each Mac or iPad runs one local model and serves it
over [iroh](https://github.com/n0-computer/iroh). Clients spread independent
requests across every device that is currently willing to take them.

This document records the architecture and the decisions behind it. What a
client has to do is in [clients.md](clients.md). The order of work is in
[plan.md](plan.md).

## What it is for

Workloads made of many independent, small inference requests, where the job is
large because of the **number** of requests, not the size of any one. The
motivating case is bulk image analysis with small vision-language models:
hundreds of thousands of images, each a few seconds to a minute of inference.
On one machine, a job like that can run for months.

**The goal is gross throughput**: completed requests per hour across the whole
mesh. The latency of any single request matters only in that it must finish
inside the client's deadline.

## What it is not

- **Not distributed execution of one model.** No device ever holds part of
  another device's model. Every request runs entirely on one device.
- **Not a durable job queue.** Clients own their work: what still needs doing,
  what has been done, what to retry. conflux executes requests and returns
  results. A request lost with a host is retried, and nothing more is promised.
- **Not a cloud service.** There is no central server and no coordinator. A
  mesh is the devices that are running conflux at the moment. A gateway can
  send a request to a paid API its owner set up, as its owner decides, and
  never one that asks to stay on the owner's devices
  ([Paid endpoints](#paid-endpoints)).
- **Not tied to any one client.** Any application that can speak the client
  contract can use a mesh.

## Shape

```
client ──HTTP, loopback──▶ gateway (Mac) ──iroh──▶ host ──▶ runtime ──▶ model
                             │                     host ──▶ runtime ──▶ model
                             └── local host         host ──▶ runtime ──▶ model
```

There are three roles:

| Role | Runs on | Responsibility |
|---|---|---|
| **Host** | Mac, iPad | Runs one user-chosen model, admits or refuses work, executes it, reports its state |
| **Gateway** | Mac | Presents the client API on loopback, finds hosts, schedules requests across them, retries and hedges |
| **Client** | Anywhere the gateway is reachable | Owns the durable work, submits requests, records results |

The Mac app is both a gateway and a host. Its own model is just one more host,
reached without iroh. The iPad app is a host only.

The gateway is the "client-side scheduler" of a decentralized design. It runs
next to the client, not in the middle of the network. Two Macs can each run a
gateway for their own clients against the same hosts. They don't coordinate
with each other, because hosts decide admission (see
[Scheduling](#scheduling)).

### Why a loopback gateway, not a client library

Clients talk to the gateway over an **OpenAI-compatible HTTP API** on
`127.0.0.1`. That means:

- **Existing clients work.** Anything that can point at an OpenAI-compatible
  endpoint can use a mesh without linking anything.
- **iroh stays in one process.** The gateway owns the iroh endpoint, the
  keychain items, and the allow list. Clients need none of them.
- **The protocol inside the mesh can change** without changing clients.

A native client library may come later. It would be a convenience over the
same contract, not a separate protocol.

## Hosts

### One model at a time

A host serves exactly one model, chosen by the person running it. Changing
models is an explicit action on that device. The scheduler never loads,
unloads, or swaps models.

That choice removes model placement, load-cost estimation and cross-device
memory planning from the problem. A host's memory use is predictable. What it
offers stays stable until someone changes it.

**Different devices will serve different models.** Device memory limits what
each can run: an 8 GB iPad can't hold the same model as a 48 GB Mac. So a mixed
set of models is the normal case, not an exception, and every part of the
design assumes it.

### Slots

A host offers a number of **slots**: requests it will run at once. A slot may
be a serial execution or one sequence in a continuously batched set. The
scheduler doesn't need to know which, only how many slots are free.

Each host's slot count comes from measuring that device with its model
([plan.md](plan.md), Phase 0). Batching several sequences is often the biggest
single throughput gain on one device. Generating tokens is limited by memory
bandwidth, so one sequence leaves most of the GPU's compute unused.

The in-process runtime's slots change while it serves: each slot is its own
llama.cpp context on the shared model, made or freed on its own. A slot that
goes while a request runs in it retires: it takes nothing new, and still
counts until the request ends, so the scheduler, which counts requests
running, sees exactly the free slots. Its owner may instead stop the request,
the newest first. The host then answers `busy`, which isn't a failure, so the
gateway sends the request to another host. No slots frees the model once its
last request ends, and leaves a device's gateway sending all its work to
peers. `llama-server`'s slots are fixed when it starts.

### States

| State | Meaning |
|---|---|
| **Ready** | Model loaded, has free slots |
| **Busy** | Model loaded, every slot in use |
| **Draining** | Finishing what it has, accepting nothing new |
| **Paused** | Accepting nothing, by choice or by resource policy |
| **Starting** | Loading its model, or checking that the model reads its input |
| **Failed** | Can't serve until a person changes something, and says why |

**Offline** is not a state a host reports. The gateway infers it when a host
stops answering. Every host is treated as opportunistic: a MacBook's lid
closes, an iPad's app leaves the foreground, a desktop's owner starts something
heavy. The design assumes any host can disappear at any moment, mid-request.

### Resource policy

A host refuses work before it hurts the device. It watches:

- **Memory pressure**, not just free memory. Unified memory is shared by the
  CPU, the GPU and the rest of the system. Sources: `DispatchSource` memory
  pressure events, `os_proc_available_memory()` on iPadOS, Metal's
  `recommendedMaxWorkingSetSize`. A warning halves a host's slots, and
  critical pressure pauses it. Pausing frees nothing, though: the model's
  weights and each slot's context stay loaded, and most of that memory is
  wired for the GPU, which the system can neither compress nor page out. So
  when pressure stays critical for 5 seconds, a host whose slots can change
  (the in-process runtime, on a Mac or an iPad) unloads its model, stopping
  what runs so gateways send it elsewhere, and says why. Once pressure has
  been normal for a minute it loads the model again with its owner's
  slots, and checks it again (*Self-check*). A host's start runs to its end
  even if the task that asked for it is cancelled: only stopping the host
  stops it. A model that brings pressure back to critical within 10 minutes
  of loading waits twice as long the next time, up to 30 minutes
  (`MemoryRelief`). `llama-server` can't change its slots, so it's only
  paused.

  On an iPad, `os_proc_available_memory()` is a limit for conflux alone.
  With the increased-memory-limit entitlement it can be nearly all of the
  iPad's memory, more than the device can spare once a model is wired. An
  8 GB iPad Pro serving a 4B vision model ran the whole device short:
  iPadOS ended hundreds of other processes, and then conflux, while conflux's
  own limit still showed room. So the iPad's fit estimate counts on no more
  than the iPad's memory less 3.5 GB (`ModelFit.systemReserve`), and the
  iPad shows the device's memory pressure beside its own headroom.
- **Thermal state** (`ProcessInfo.thermalState`). Fanless devices, meaning
  every iPad and MacBook Air, throttle under sustained load. A host lowers its
  slot count as it heats up, keeping at least one, and pauses at `.critical`.
  Its owner can have it pause at `.serious` too, until it's back to `.fair`:
  a device serving for hours while charging otherwise stays hot, and heat
  ages a battery. The system slows the chip without saying so, so a host
  can report only what it does itself.
- **Power**: on battery or not, battery level, Low Power Mode.
- **Its owner**: a person can pause or drain a host at any time. Draining a
  Mac drains its gateway too: it finishes the requests its clients sent, on
  any host, and answers new ones `503`, so the Mac can stop without cutting
  anything off. Pausing is for the host alone.
- **Sleep**: a Mac keeps itself out of idle sleep while it serves, and
  while anything it runs or relays is unfinished (`IdleSleepHold`, a
  `ProcessInfo` activity with `.idleSystemSleepDisabled`). Left to idle sleep,
  a serving Mac is woken over the network by peers' requests, starts running
  them, and is put back to sleep mid-request, every few seconds: one night of
  that ended in a Mac resetting during a sleep transition, with no panic
  report. Closing the lid still sleeps it.

### Self-check

A vision model whose image encoder or projector fails doesn't report the
failure. It describes an image it never saw, fluently. So before a host reports
Ready, it renders five random characters in an image, asks the model to read
them, and checks the answer. It does this three times with fresh text, and
all three must pass, allowing one mistake in each: a character misread, added
or dropped, or two neighbours swapped. A working model
reads them every time. A model that can't see the image, or that reads it
badly because it's misconfigured, gets some right by luck, and one probe
wouldn't tell the difference. A host that fails the check reports Failed and
says why.

### iPad hosts

An iPad takes part while the app is in the foreground. The intended setup is an
iPad plugged in, on a stand, running overnight. The app:

- keeps the screen awake (`isIdleTimerDisabled`) while serving;
- requests the `com.apple.developer.kernel.increased-memory-limit` entitlement;
- withdraws from the mesh when it leaves the foreground, and finishes or gives
  up its in-flight work;
- serves only while charging, unless its owner says otherwise;
- runs no gateway, and uses no other device's host: it serves its own;
- listens for peers on a Unix socket in its container rather than a
  loopback port. A Mac's host service checks that a loopback connection came
  from conflux itself; iPadOS has no way to ask, and a socket in the
  container is out of other apps' reach. apple-iroh's
  `apple_iroh_expose_unix` carries peers' streams there.

## Model identity

A model name like "a 4B vision model" isn't specific enough for clients that
keep results. Two hosts serving "the same model" can differ in:

- **the artifact**: weights, version, quantization, identified by a content
  hash;
- **the runtime**: engine and version;
- **preprocessing**: image resizing, token budgets, chat template.

Hosts advertise all three. Every response says which model produced it, in the
OpenAI `model` field, with runtime and artifact hash in `system_fingerprint`.
So does a model's refusal, beside its `error`.
Clients record that per result ([clients.md](clients.md)).

**Results are not bit-for-bit reproducible**, even at temperature 0. Batch size
and hardware change the floating-point arithmetic. What is reproducible is
knowing exactly which configuration produced a result.

To keep results comparable, a given artifact runs on the **same runtime on
every host**. conflux won't serve one artifact through llama.cpp on one device
and through MLX on another under the same name.

## Scheduling

### Matching

A request names what it can accept:

- **An exact model**: only hosts serving that artifact.
- **A preference list**: the first available of several acceptable models, in
  the client's order.
- **Any model with a capability**, for example vision input: any host that
  qualifies.

conflux never decides that one model is "better" than another. Substitution
happens only as far as the client allows, and the response always names what
actually ran.

What a request accepts narrows to what its body needs, and the owner decides
when each model answers a request that doesn't name it
([What `any` promises](#what-any-promises)).

### Capabilities and tags

> **Status: built**, with a request's expected time from its size
> ([Deadlines](#deadlines), [plan.md](plan.md#phase-4-more-runtimes-and-capabilities)).

A mesh can serve small, quick models beside a large, slow one that does work
they can't. A client should be able to ask for what a request needs without
naming the model, so it keeps working when the models change. And the large
model's few slots should go to requests that need them, not to whatever
asked for `any`.

What a request can need comes in three kinds, kept apart:

- **Facts conflux reads for itself**, never set by hand: `vision`, when the
  model reads images; `unfiltered`, when its runtime declines no content; and
  `context-<N>k`, at least N × 1,024 tokens of context per slot, such as
  `context-32k`. These are correct without upkeep, because they come from the
  model's files and settings.
- **The owner's judgement**, as tags: what work the owner trusts a model
  with. Whether a model writes well, or chooses well among hundreds of items,
  is something conflux can't measure from its files. The owner can. conflux
  still ranks nothing: it follows the owner's tags and the client's request.
- **Cost and speed**, measured, never named in a request. They depend on the
  host and the request as much as the model. Deadlines and the choice between
  hosts use them ([Deadlines](#deadlines)). A tag such as `large` or `fast`
  would describe the model instead of the work, and go stale as models
  change.

**Tags name the work, not the model.** A short vocabulary is documented, so
a client can rely on a tag meaning the same in any mesh, each tag with what
it promises:

| Tag | The model can be trusted to |
|---|---|
| `image-description` | Say accurately what an image shows, in plain words: subjects, actions, arrangement, faces, text |
| `image-critique` | Judge how an image works, not only what's in it: composition, light, mood, and which of several is strongest |
| `editorial` | Choose, order and cut among many items toward a goal, and say why |
| `writing` | Write prose with a voice, for people to read |
| `reasoning` | Work through multi-step problems, plans and analysis |
| `code` | Write and review code |
| `tools` | Choose and call tools reliably |

The two image tags apply only to a model that reads images, so asking for
one implies `vision`. The owner may add tags of their own, lowercase letters,
digits and hyphens, starting with a letter. They mean what the owner says,
in that mesh only. The vocabulary's tags, the facts' names, and `any` and
`text` are reserved, and so is `local`
([What `any` promises](#what-any-promises)).

The split matters most where it's least obvious. Describing photographs one
at a time, in a few literal words each, suits small models. Choosing a
sequence from hundreds of those descriptions, with no photograph sent,
doesn't: it needs `editorial` and a long context, not better vision.

**Only when asked for.** The owner can hold a model back, so it answers only
requests that name it, or name one of its tags. It answers none of the
`any` aliases, nor a request for facts alone, such as `any+vision` or
`any+context-32k`. A slow model's slots then stay free for the requests
that need it, much as `content_filter` keeps Apple's model out of the
`-unfiltered` aliases. Holding back is one of three **Answers** settings,
beside answering any request and answering as a backstop
([What `any` promises](#what-any-promises)).

**Where tags are set.** On the device that serves the model, beside its
other settings: the model file's, and Apple's model's, kept by the model's
ID, so a model chosen again gets its tags back. Tags change while
conflux serves, since they change only what a host matches. A host sends its
tags and its **Answers** setting with its model, in `/conflux/0/host`
([The host protocol](#the-host-protocol)), so every gateway in the mesh
matches the same way. Each host is matched by its own tags: two devices that
tag the same model differently are each taken at their word.

**Defaults.** conflux suggests tags, and a context per slot, for the models
it has measured or seen used, kept in a catalog in the repository, with what
each suggestion rests on ([running.md](running.md#defaults-for-known-models)).
It knows a model by its file's header, its architecture and size, not its
name. The suggestions apply the first time a model is chosen, until the
owner changes them, and they're conservative: a tag goes in only where use
or measurements show the model does that work. Any other model file starts
with no tags, answering any request. The catalog is built into conflux, and
changes with its releases: conflux fetches nothing from the internet.

Apple's model needs no file to be known. It's the same model on every device
at an OS version, so one judgement holds across a mesh, and conflux tags it
`image-description` itself, which the
self-check's images bear out. The owner sees the tag ticked, and can untick
it or tick others, like any model's. Left untagged, requests for
`image-description` would pass over a quick describer on every device whose
owner didn't think to tag it. Nothing else fits it: its 4,096 tokens rule out
work over many items, and its host refuses tools. The starter model starts
with no tags, since it proves the plumbing rather than the answers. Apple's
model changes with OS updates, its fingerprint with them, so its tags are
worth looking at again after one.

### What `any` promises

> **Status: partly built.** What the request needs is read and matched
> before sending, and each model has one of the three **Answers**
> settings, with backstops enforced by their hosts. Paid models have the
> same settings, a backstop by default, and `local` keeps a request off
> them. `/v1/models` lists each group with what all its members
> guarantee. Left: trying it all in a real mesh
> ([plan.md](plan.md#phase-4-more-runtimes-and-capabilities)).

`any`, and the terms joined to it, name a pool of models, and a pool is only
as good as its weakest member. `any` reaches every model not held back,
backstops last: from the starter model to a 31B one, and from Apple's model's 4,096
tokens to tens of thousands. A request found out what a model can't do by
being declined, which cost time, until the gateway read what it needs, and a
client still can't tell beforehand which model it will get. Paid remote endpoints join the pool
too, as backstops unless their owner sets otherwise
([Paid endpoints](#paid-endpoints)).

Gateways that serve many models to many clients have settled on a few
rules, and conflux follows them:

- **The owner sets what a name reaches, and a request can only narrow it.**
  LiteLLM's model groups and OpenRouter's presets work this way. In conflux
  the owner's tags are the groups, and each model's **Answers** setting says
  when it answers.
- **A floating name says so.** Every name starting `any` floats. An exact ID
  never does, `apple-on-device` aside ([Runtimes](#runtimes)). The response
  always names what ran.
- **Check before sending.** What a request's body needs is matched before it
  goes to a host, as OpenRouter's `require_parameters` does, rather than
  found out from a refusal. Refusals still go to another host,
  as a safety net.
- **Honor the owner.** If the owner lets a model answer `any`, paid or not,
  it does. conflux gives the owner ways to shape that, and clients ways to
  narrow it, and overrules neither.

**Answers.** *Built.* Each model has one of three settings, beside its
tags, in place of the switch that held it back. The app sets it with a
picker beside the tags, and `conflux serve` with `--answers any|asked|backstop`,
where `--only-when-asked` still means `asked`:

| Answers | The model takes |
|---|---|
| Any request it meets | Every request whose terms it meets. The default for a model file |
| Only when asked | Its ID, and requests naming one of its tags, never `any` or a request for facts alone. What holding back did before |
| As a backstop | Requests it meets, but only when no other host the request accepts can take it in time: every other one declined it or would miss the deadline waiting for a slot, or none is serving. Its exact ID reaches it directly. The default for a paid endpoint |

A backstop comes after every other host the request accepts, whichever
choice in `Conflux-Models` that host meets, so a client that accepts a
model that isn't a backstop anywhere in its list gets that before a
backstop. Between backstops, the client's order holds, then the quickest.
Overflow is deliberate: a batch larger than the other hosts can finish in
time spills over to the backstop, which is what it's for. **A request with
no deadline never overflows.** It waits for the other hosts, as it does
now, and goes to a backstop only when every other one declined it or none
is serving. Only a client that says how long it can wait lets a backstop
take work the mesh would finish later. The gateway judges that from what it
already estimates: when no other host has a free slot, the wait expected
for one, from each host's typical time and the requests ahead, and the
quickest host's expected time for a request this size, must fit in what's
left of the deadline. A request that waits anyway, because the wait looked
short, stops waiting while a backstop could still finish it, with twice the
backstop's expected time to spare, and goes to the backstop if no slot came.
Those waits, and the `Retry-After` it answers with, count only the hosts
that aren't backstops, unless a backstop may take the request. A runtime
error on the only other host still gets its one more try there first; a
backstop takes the request, as `unavailable`, only when that fails too, or
the host can't be reached. A backstop's refusal of a request from an older
gateway isn't counted as a decline in `/health`.
What limits a
paid backstop is its rate, in requests per minute, and its daily cap on
requests, both of which its owner must set. conflux still ranks no models:
which models are backstops is the owner's choice.

**An answer from a backstop says why** it was sent there, *built*, in
`Conflux-Backstop`: `declined`, `deadline` or `unavailable`. `/health`
counts what each backstop answered, and why.

**The host enforces it, not just the gateway.** *Built.* A host sends its setting in
`/conflux/0/host`, as `answers`. A gateway that knows backstops marks each
request it sends to one with `Conflux-Backstop` and the reason, or `named`
when the request named the backstop's exact ID in `Conflux-Models`, which
the host can't see. A host set as a backstop declines any request without
that mark, `unsuitable`, unless the body's `model` is its exact ID. A
gateway holds its own backstops to the same rule. A gateway from before backstops would take one
for a model that answers its tags first. Instead, its requests are
declined, cost nothing, and go to another host. The host also keeps
sending `only_when_asked` as true, so an older gateway leaves it out of
`any`.

**What the request needs.** *Built.* The gateway reads what a request's
body needs and adds it to what the client asked for. These needs only
narrow, and they apply to an exact ID as much as to `any`:

- An image needs `vision`.
- A request clearly too long for a model's context leaves that model out:
  a prompt of more than 1.25 times its context per slot, its text counted
  as [deadlines](#deadlines) count it, at four characters a token. It's
  rough, so a request that's close still goes, and is declined and sent
  elsewhere as before. Images and `max_tokens` aren't counted: what an image
  costs differs by model, and runtimes stop writing when the context is
  full rather than decline.
- A `response_format` that uses what a host can't enforce, such as
  `pattern`, leaves that host out. Each host lists in `/conflux/0/host` the
  schema keywords its runtime can't enforce, in `unenforced`, since that
  differs by runtime and version: `pattern` for llama.cpp in the app, and
  for Apple's model `pattern`, `minLength`, `maxLength`, `format`, `allOf`
  and `prefixItems`. An `items` that lists a schema for each place counts as
  `prefixItems`, and a `format` that no runtime enforces, such as `email`,
  counts as nothing. What only a host can see in a schema, such as one that
  refers to itself, is still declined and sent elsewhere.
- `tools` leaves out hosts that refuse tools, such as Apple's model's,
  which says so with `refuses_tools` in `/conflux/0/host`.

When no served model meets them, the request fails at once, with `400` and
`error.code` set to `unsupported_by_model`, naming what nothing served,
rather than being tried and declined. A peer from before this lists nothing,
and is taken to accept schemas and tools, as before.

**Groups.** *Built.* `any` is a group, and so is each tag: the models a
request naming it reaches, matched as the gateway matches the request.
`any+<tag>` reaches the models the owner tagged with it, those that answer
only when asked included, and `any` every model not held back. Both reach
backstops, last. `/v1/models` lists each group in `groups` beside `data`, so
a client that builds a list of models from `data` doesn't show groups as
models: `any`, then the vocabulary's tags in its order, then the owner's
own. A group is listed while a host serving a model it reaches is in the
mesh: one at its rate, paused or busy counts, so a group doesn't change
with a moment's availability, and one that failed or left doesn't. Each
host is matched on its own model, as the gateway matches requests, so a
model two hosts label differently is a member if either host's copy is
reached, and a backstop only if every copy reached is one. Each group has
`id`, the name to send; `tag`, except for `any`; `members`, the IDs of the
models it reaches; `backstops`, those of them that answer only as a
backstop; `paid`, whether any of them costs money; and `guarantees`, what
every member holds to on every host it's reached on, backstops included,
since a request can reach them:

| Guarantee | Every member |
|---|---|
| `vision` | Reads images |
| `tools` | Takes `tools` |
| `unenforced` | Enforces every `response_format` schema keyword but these, which some member can't |
| `unfiltered` | Declines no content |
| `local` | Is served on the owner's devices, never a remote endpoint |
| `context_tokens` | Holds at least this many tokens per slot: the smallest member's. Left out when a member doesn't say, as a peer from before it was reported doesn't |

A client sees before sending that `any+editorial` may reach a paid
endpoint, or that `any` holds a model with 4,096 tokens. The guarantees are
what the gateway checks a request's needs against, so the gateway leaves
no member out of a request that needs no more than its group guarantees.

**`local`.** *Built.* A fact, met by every model served on the owner's
devices, backstops included, and never by a remote endpoint, whatever its
**Answers** setting. A client whose data must stay on those devices, such as
personal photographs, or whose work mustn't cost money, asks for
`any+local`, whether or not the mesh has a remote endpoint yet, so the
request keeps its meaning when one is added. When the mesh's own models
decline it, the client gets their refusal, never a paid backstop's answer.
`local` is reserved: it can't be an owner's own tag, and a tag already named
that stops matching as a tag and is dropped from the model's tags.

**Compatibility.** Every name a client sends today keeps its meaning. Bare
`any` still reaches every model not set to answer only when asked, a missing
`model` still means `any`, and the four aliases stay. What changes is that a
model never gets a request it couldn't have answered, backstops answer last,
and `/v1/models` gains `groups`, which a client that doesn't read it can
ignore. An owner's list of what each paired client may reach, as LiteLLM and
OpenRouter put on keys, is for later.

### Hosts pull, the gateway holds a short queue

A host with a free slot **asks** a gateway for work. Gateways don't push and
hope. A gateway keeps a control stream open to each host and tells it how much
compatible work it holds. When a slot frees, the host asks one of its gateways
for the next request, taking gateways in turn.

This gives the properties the design needs, without coordination between
gateways:

- **Work-conserving.** No slot sits idle while compatible work is waiting.
- **Proportional to speed, automatically.** A faster host frees slots more
  often, so it asks more often and takes more work. There are no performance
  weights to tune.
- **Admission belongs to the host.** It asks only when it can run the work.
  Gateways never race each other for a slot.
- **Fair between gateways.** The host takes them in turn.

A host asks for **one request more than it has free slots**. The next input is
then already transferred when a slot frees, so a network round trip never idles
the GPU. A slow host gets no extra request: a request waiting behind a long one
on a slow device can blow a client's deadline.

**How it's built today.** The gateway dials each host and the host never
dials back, so the host can't ask for work on a connection of its own.
Instead the gateway keeps a status request open to each host, and the host
answers it the moment its slots change ([The host protocol](#the-host-protocol)).
A freed slot reaches the gateway in half a round trip, and its next request
follows at once. When more than one host has a free slot, the request goes
to the quickest by typical time, or to one not yet timed, so it gets a
typical time. A host's typical time is of the requests it completed: a
refusal, often quick, would make it look faster than it is and send it more
to refuse. Two things close the remaining gap:

- **One request ahead, on fast hosts.** When no host has a free slot, the
  gateway sends a request ahead to a fast host, where it waits for that
  host's next slot, ahead of anything else. A host holds one such request at
  most, whichever gateway sent it, and only if it would still finish inside
  its deadline after waiting behind a whole request. Fast means a typical
  time within 1.5 times the quickest host the request could use, and at most
  20 seconds. A slow host is never sent work to wait, and neither is this
  Mac's own host, which has no round trip to hide.
- **A lost slot isn't a lost request.** When two gateways send to the same
  free slot, the host takes one. A request to a fast host may wait there,
  if nothing else is waiting, so the other usually waits on the host
  instead. Otherwise the host says busy, and the gateway puts the request
  back in its queue for the next slot, on that host or another, rather than
  answering 429. Gateways still race for a freed slot. Taking them in turn
  is for later ([plan.md](plan.md), Phase 5).

### Deadlines

The gateway queues requests only briefly, and it **always answers inside the
client's deadline**: with a result, with 429 and `Retry-After` when no slot will
free up in time, or with 503 when hosts failed and time ran out. It doesn't send
a request to a host whose expected finish would pass the deadline. With this
guarantee, a client timeout means one thing: the gateway is stuck. A busy mesh
never looks like a dead one. See [clients.md](clients.md).

**A request's expected time, from its size.** Every answer llama.cpp gives
carries its token counts and timings, so each gateway learns a pace for each
host from the answers it completed there: seconds for each prompt token read
and each token written, how many tokens the host's model makes of an image
and of the chat template, how much it usually writes, and the seconds left
over, the network's among them. Each is weighted towards recent answers, as
the typical time is. A request is sized from its body before it runs: the
characters of its text, about four to a token, its images, and its
`max_tokens`. It's expected to write what the host usually writes, or its
`max_tokens` if that's fewer, since most answers stop well before their
limit. So a slow model takes a short request inside a tight deadline and is
passed over for a long one, and between hosts with free slots a request goes
to the one expected to finish it soonest. The same expected time decides
whether a host takes a request ahead, and when a copy counts as straggling.
`/health` shows each host's `pace`.

Until a host has been timed, or with images until it has read one, it has
no pace, and its typical time stands, the same for any request. So does
Apple's model's, whose answers carry no timings. A first guess from the
model file's size and the chip, before the first answer, isn't built: a host
not yet timed is tried first, as before, so it soon has a pace.

### Failures and stragglers

- **A host disappears mid-request**: the gateway sends the request to another
  host if the deadline allows, and otherwise answers 503.
- **The tail of a batch**: when the gateway's queue is empty and fast hosts are
  idle, it sends copies of requests still running on slow hosts to the idle
  ones, takes the first answer and cancels the rest. The client sees one
  answer. Request IDs make this safe ([clients.md](clients.md)).

  In detail: a request **straggles** once it has run twice its host's typical
  time, or three times for a request sent ahead, which may first wait behind
  a whole request. If nothing at all waits at the gateway, the gateway sends
  one copy of a straggler to the quickest host that has a free slot, serves
  a model the request accepts, and would finish inside its deadline. The
  first answer goes to the client and the other copy is cancelled: a host
  this gateway runs stops its task, and a peer's host is told by request ID
  ([The host protocol](#the-host-protocol)). A cancelled copy isn't a
  failure. A copy that fails while the other runs waits for the other, and
  so does a copy a model declines: a refusal, often quick, isn't the answer
  while the other copy may still give one. Both
  copies run inside the client's deadline, so the answer still comes in
  time, and a request with an `Idempotency-Key` still has one result. As
  soon as any request has to wait, copies still running are cancelled and
  their slots go to it: a copy never holds up new work. With a preference
  list, the copy can go to a host serving a less preferred model, as any
  request can, and the answer names the model that ran.
- **A client gives up**: when a client closes its connection before the
  answer, the gateway stops the request, waiting or running, the way it
  cancels a hedged copy, and its slot goes to work still wanted. That isn't
  the host's failure either. Clients that sent the same `Idempotency-Key`
  share one request, which runs on while any of them still waits; once the
  last has gone it stops, and the key starts it again. A host does the same
  when a peer's gateway closes the connection a request came on.
- **Idle-with-work is a bug.** The gateway counts time a compatible host spends
  idle while compatible work is waiting. That number should be close to zero,
  and it is the first one to look at when throughput disappoints.

### Monitoring

Each gateway keeps, for the mesh and for each host it schedules to, what the
USE method asks of a resource, a host's slots here, with throughput:

- **Utilization**: slot-seconds spent running a request over slot-seconds
  offered, in the last ten minutes. A slot is offered while the host takes
  work in it, or while it finishes a request after being drained or cut.
  Two slots, one busy throughout, is 50%. The mesh's is every host's added
  up, hosts that have left since included.
- **Saturation**: requests waiting at the gateway now; how long requests
  waited there for a slot in the last ten minutes, as a median and a 95th
  percentile, those that got one at once included; idle-with-work seconds;
  and each host's request time in the last ten minutes, as a median and a
  95th percentile. The typical time follows the median, and hedging exists
  for the tail it hides.
- **Errors**: failures by kind (not answering, server error, busy, out of
  the client's time), for the mesh and by host; and for each host, why its
  last failure happened and when. The counts say how often a host fails
  but not why, and a host can keep failing while its status says it's
  available. Without the reason here, it would have to be read on the
  failing device.
- **Declines**: requests a host refused that another might take, by reason
  (content the model declined, too long for it, something it doesn't do),
  and the seconds they took, for the mesh and by host; and for the mesh,
  how many another host then answered (`rerouted`). They aren't failures
  and don't count against a host, but each holds a slot and spends the
  request's time for nothing, so a mesh that sends many requests to a
  model that declines them is slower than its utilization suggests. The
  declined time is already in utilization, as busy slot-seconds. Each
  response names the models that declined it first, in `Conflux-Declined`
  ([clients.md](clients.md#record-which-model-answered-per-response)).
- Completions, and completions per hour.

The window shows them, and so does `GET /health` for a client with the token
([clients.md](clients.md#the-api)). Each scheduler also keeps a day of each
host's activity by the minute: requests completed and failed, the tokens
read and written, from the `usage` and `timings` in each answer, and slot-
seconds busy and offered. The status charts show it, by host: requests or
tokens stacked, or utilization as a line for each, with a red mark where a
host failed. Selecting a mark names the hosts that failed there, and the
legend counts each host's failures. It's kept in memory, and a host that
leaves keeps its history.

All of that is gone once conflux quits, and a night's run that went wrong
is read the next morning, so each device also writes an event log,
`mesh.log` ([running.md](running.md#the-mesh-log)). The scheduler writes
each host's state when it changes, coalescing ready and busy, which change
with every request; once it has held for five seconds; and at most once a
minute per host, each line with the time its state began, so a host that
flaps can't fill the file. Every five minutes it sums up what each host
completed, declined and failed, with the last failure's reason, which is
how a host that answers but refuses all its work shows up. The node adds
its starting and stopping, the peers it trusts, and the device sleeping
and waking. It names hosts by their scheduler IDs and devices by their
kind, never by name, and keeps at most twice 4 MB.

A host that leaves the scheduler and comes back with the same ID keeps its
counts too, and its `rejoined` count goes up by one. A peer's hosts leave
when the peer disconnects, and a host after its first leaves when the
peer's status stops listing it, so a host that flaps would otherwise start
from nothing each time: its completions would stop matching the chart and
the gateway's own total, which both outlast it, and the failures that made
it flap would be the ones lost. Counting from the start, with the number of
times it came back beside them, keeps the history and still shows the
flapping. This device's own hosts come back the same way when conflux stops
and starts.

A host on another device is shared with other gateways, which this gateway
can't see. So a host counts its own slot-seconds, busy and offered,
whichever gateway sent the work, and reports them in its status
(`busy_slot_seconds`, `slot_seconds`). The gateway takes the difference
between two statuses as what the host did between them, so a peer's host's
utilization is the host's own. A host from before it counted is measured
by this gateway's requests alone.

Each host also says what kind of device it runs on, so a measurement can name
every device's chip without anyone looking it up, and throughput can be read
against GPU cores and memory. The window shows it beside each host, under
Models and Mesh, as `M4 Pro, 16-core GPU, 48 GB`, and `/health` gives it in
full. A host reports, in its status's `hardware`:

| Field | On a Mac | On an iPad |
|---|---|---|
| `chip` | `machdep.cpu.brand_string`, such as `Apple M4 Pro` | Metal's name for the GPU, without ` GPU`, such as `Apple M1`, when the CPU's brand string doesn't name the chip |
| `performance_cores`, `efficiency_cores` | `hw.perflevel0.physicalcpu`, `hw.perflevel1.physicalcpu` | the same |
| `gpu_cores` | IOKit: the `AGXAccelerator`'s `gpu-core-count` | left out: iPadOS has no IOKit for apps |
| `memory_bytes` | `hw.memsize` | the same |
| `model_identifier` | `hw.model`, such as `Mac16,8` | `hw.machine`, such as `iPad13,4` |

A field the system doesn't give is left out, never guessed from a table of
models. It's the class of hardware only: no serial number, hostname,
hardware UUID or anything else that tells one device, or its owner, from
another of the same kind. The field is optional, so hosts from before it
was added still work, and show no hardware.

Idle-with-work is measured where it happens. For this Mac's own host, the
gateway holds the slots, and the count is exact: seconds the host had a free
slot while a request it could run waited. A host on another device may have
a free slot the gateway doesn't know about yet, or be full with other
gateways' work, so it counts its own free seconds and reports them in its
status. The gateway counts the part of that free time spent while work for
that host waited here. Between two reports, it takes the share of the time
that work waited, which is exact while a mesh is saturated, the case the
number exists for. The mesh's figure is the hosts' added up.

## Transport and trust

### iroh, through apple-iroh

Hosts and gateways connect over iroh: QUIC with TLS 1.3, where each device's
identity is an Ed25519 public key. iroh hole-punches a direct path when it can
and falls back to a relay when it can't. That works whatever network each
device is on.

conflux uses [apple-iroh](https://github.com/misterbisson/apple-iroh), which
packages iroh as a static XCFramework behind a small C ABI. Its model fits
conflux as-is:

- A host runs an HTTP server on loopback and **exposes** that port over iroh.
- A gateway **forwards** a local port to each host's endpoint ID.
- Everything between them, including control streams, requests, results and
  cancellation, is HTTP over that forwarded connection.

Requests need little bandwidth. An image sized for a vision model is a few
hundred KB, so even a fast mesh moves well under 1 MB/s, and a relayed path is
fine. Connection setup takes seconds, but it happens once per host per session.

Copying a model is another matter. One iroh connection moved 25 to 45 MB/s on
a direct path, measured between two processes on one M4 Pro Mac, and each end
spent about one core doing it: the limit is iroh's QUIC on a single
connection, not the network or apple-iroh's forwarding. Two streams on one
connection share that rate evenly, so parallel ranges wouldn't be faster. A
3 GB model and its projector take one to two minutes at that rate, and longer
over Wi-Fi or on an iPad's slower cores. A relayed path is much slower: n0's
public relays don't publish their limits, and its paid shared relays are
listed at 5 MB/s, so a relayed copy takes ten minutes or more. Meanwhile,
completions on the same connection wait tens of milliseconds longer for their
first bytes, against completions that take seconds.

The apple-iroh changes conflux needs are listed in [plan.md](plan.md). All of
them are additive, keep today's defaults, and stay compatible with apple-iroh's
other users.

### The host protocol

What a gateway and a host on another device say to each other, over the
forwarded connection. It's versioned in its paths, `/conflux/0/…`, until
apple-iroh lets conflux name its own ALPN.

A device can serve more than one host to its peers: its model file and Apple's
model. The first, the model file's, or Apple's model when there's no model
file, answers every request that doesn't name a host, as it always has. Each
request names any other in `Conflux-Host: <host>`, with the host's ID on the
device, `apple` for Apple's model. A gateway also says what it knows of a
model beyond what every gateway does, in `Conflux-Knows`: `paid`, and a host
lists a paid model it shares, and answers for it, only to a gateway that
says it ([This Mac only, or shared](#this-mac-only-or-shared)).

- `GET /conflux/0/host`: the host's model, availability, the slots it takes
  work in now, how many are busy, how many requests are held waiting for a
  slot (`held`), its typical request time, how many seconds it has had a free
  slot since it started (`free_seconds`), the slot-seconds it has spent
  running requests and offered since it started (`busy_slot_seconds`,
  `slot_seconds`, [Monitoring](#monitoring)), the hardware it runs on
  (`hardware`, below), none for a paid endpoint's model, `limited_seconds`
  with the reason in `detail` for a host allowed no request until then,
  such as a paid endpoint that has used its requests
  ([This Mac only, or shared](#this-mac-only-or-shared)), and `generation`,
  which counts its status changes. A gateway from before `limited_seconds`
  reads such a host as available with no capacity, for a wait of a minute
  or less, or paused, for longer.
  The model carries its `contextTokens` per slot, its `tags` and `answers`,
  `asked` or `backstop`, as well ([Capabilities and tags](#capabilities-and-tags),
  [What `any` promises](#what-any-promises)), the last two left out when
  empty or `any`, with `onlyWhenAsked` true for `asked` and `backstop`
  alike, for gateways from before `answers`, and, left out the same way,
  `refusesTools` and the schema keywords its runtime can't enforce,
  `unenforced` ([What `any` promises](#what-any-promises)). A host from
  before those two is taken to accept tools and every schema. A gateway from before them
  ignores all three, and sends a held-back model requests for `any` until
  it's updated. A host from before them has no tags, holds nothing back,
  and gives no context, so no `context-<N>k` request reaches it. A change
  to any of them is a change of status, so gateways hear of it at once. `host` names the host it describes, and `hosts` lists every host the
  device serves, the first first. A gateway follows that list: each host
  after the first becomes a host of its own in the gateway's scheduler,
  `peer-<short ID>-<host>` beside the first's `peer-<short ID>`, and leaves
  when the list drops it. The list changes while the device serves, as its
  owner turns a model on or off: a host turned off leaves the list at once,
  so gateways send it nothing new, and finishes what it runs, or stops it
  at once, each request going to another host. With `Conflux-After: <generation>` and `Conflux-Wait:
  <seconds>` (5 at most), the host holds the request until its status has
  changed since that generation, or the wait is over. The gateway always
  has one of these open, waiting a second, so it hears of a freed slot at
  once. That's also the heartbeat: a connection iroh reports closed counts as
  lost at once, and three unanswered asks in a row count as lost too.
- `POST /conflux/0/complete`: one chat completion, with the time left in
  `Conflux-Timeout` and the copy's ID in `Conflux-Request-ID`.
  `Conflux-Prefetch: 1` says the request may wait on the host for a slot.
  `Conflux-Backstop` marks a request sent to a backstop, with why, and a
  backstop declines one without it, `unsuitable`, unless the body names its
  exact ID ([What `any` promises](#what-any-promises)).
  `Conflux-Outcome` says what became of it: `completed`, `rejected` (the
  runtime refused it, a 4xx the gateway passes on), `unsuitable` (refused
  here, though another host might take it: content the model declined, or a
  request too long for it), `busy`, `unavailable`, `failed` (the runtime
  answered with a server error: the host is up, and another try may work),
  or `cancelled`. Gateways that predate `failed` read it as a server error
  from its 5xx status. `busy`
  covers a host held back on purpose as well as one whose slots are full:
  paused, draining, resting, or limited to no slots by resource policy. It
  answered, with no slot to give, so the gateway doesn't count it as not
  answering; `unavailable` is for a host that's starting, has failed, or
  doesn't answer at all. A completion names the model that ran,
  as the host saw it, and a refusal the model that refused.
  `Conflux-Slots: <generation> <capacity> <active> <held>` says how the
  host's slots stand once the request has left its slot, so the gateway can
  send the next request without waiting for the status that says the same,
  and `Conflux-Limited: <seconds>`, for a host allowed no request now, how
  long until its next ([This Mac only, or shared](#this-mac-only-or-shared)).
- `POST /conflux/0/cancel`, with `Conflux-Request-ID`: stops that completion,
  running or waiting for a slot, and its answer says `cancelled` once it has
  left its slot. In-process, generation stops at the next token. A cancel
  that arrives before its request is remembered for a minute, and the
  request is answered `cancelled` without running.
- `GET /conflux/0/files`: the files of the model the host serves, so a peer
  can copy them: `model` and, for a vision model, `projector`, each with its
  name, size and SHA-256, and the `model_id` and `fingerprint` it serves
  them as. Empty when it serves no model file, or only Apple's model. The
  hashes are the ones the host made of its files to fingerprint them, so
  listing reads nothing again.
- `GET /conflux/0/files/model` and `GET /conflux/0/files/projector`: the file,
  sent from disk a chunk at a time, each chunk read only once the connection
  has taken the last, so a file of gigabytes takes a megabyte of memory.
  `ETag` is the file's SHA-256 in quotes. One range, `Range: bytes=N-` or
  `bytes=N-M`, gets `206`, and one past the end `416`. With `If-Range`
  naming another version, the whole file comes back with `200`, so a copy
  resumed after the file changed starts over rather than splicing the two.
  `If-Match` naming another version gets `412`.

A host sends only the files it serves, chosen by those two names from the
paths it was started with, never a path from the request. A transfer holds no
slot.

**Admission belongs to the host.** A request from a peer's gateway runs only
if one of the host's slots is free now, whichever gateway sent it. It
queues there only if it was sent with `Conflux-Prefetch`, no other request is
held, and it would still finish in time after waiting behind a whole
request. Otherwise a host with no free slot says `busy`, and the gateway,
which holds the queue, waits for the next slot. No slot is promised twice.

A host from before host pull sends no `generation`, answers a status request
at once, and ignores `Conflux-Prefetch`. A gateway asks it every second and
sends it nothing ahead, as before.

A device from before it could serve more than one host sends no `host` or
`hosts`, and ignores `Conflux-Host`. A gateway sees it as one host, its
first, as before, and names a host only to a device whose status listed it.
If a device that doesn't say which host it answered for is asked for one by
name, the gateway counts that host offline rather than take the first for
it. A gateway from before ignores the new fields and sends no
`Conflux-Host`, so it sees the first host, as before. Neither change needs a
new protocol version: both ends read what the other leaves out the way they
always have.

A host that serves no model still answers, so its peers see "serves no model"
rather than silence.

**The host service accepts connections only from its own process.** It
listens on loopback, where apple-iroh delivers peers' streams, and it has no
token. So it checks that the other end of each connection is a socket this
process holds, which is true of apple-iroh's and of no other program's. The
gateway side has a gap: the loopback port apple-iroh opens for each peer
takes connections from any local process, which can then reach that peer's
host without the gateway's token. Closing it needs a change in apple-iroh
([plan.md](plan.md#apple-iroh-changes)).

### Trust

- **Each device keeps its own secret key.** It is stored in the keychain as
  `ThisDeviceOnly`, never synced, so a device's endpoint ID is stable across
  launches and no two devices can answer as one.
- **Each device publishes its public endpoint ID** to iCloud Keychain as a
  synced item, one item per device, keyed by the ID. The set of those items is
  the **device directory**, and the devices in it are trusted. It contains
  only devices signed in to the same Apple Account and running conflux.
- **Both sides accept only trusted IDs**, and an empty list accepts nobody. A
  device that can't read the directory trusts nobody from it, rather than
  everyone.
- **Devices refresh their published item regularly.** Items that stop being
  refreshed are eventually treated as gone.

**The item.** A generic password, synchronizable, in the data protection
keychain:

| Attribute | Value |
|---|---|
| service | `conflux.device` |
| account | the endpoint ID, 64 lowercase hex characters |
| access group | `<team ID>.com.caseybisson.conflux.devices` |
| accessible | after first unlock (a synced item can't be `ThisDeviceOnly`) |
| data | JSON: `{"name": "Studio", "published": "2026-11-07T12:00:00Z"}` |

`name` is the Mac's computer name, from Sharing settings, for the window.
`published` is when the device last wrote the item. Only the public key is in
it; the secret key is a separate item, in the app's own group, not synced.
An item that doesn't parse, or whose account isn't an endpoint ID, is
skipped, not trusted.

**The access group.** conflux uses its own service names and access groups,
and shares no keychain items with any other app. The app's entitlements give
two groups, both with the team's prefix as `$(AppIdentifierPrefix)`, so no
team ID is written in the repository: first the app's own,
`$(AppIdentifierPrefix)$(PRODUCT_BUNDLE_IDENTIFIER)`, which stays the default
and so keeps the device key where it was; then the directory's,
`$(AppIdentifierPrefix)com.caseybisson.conflux.devices`, which every build of
the app shares. A Debug build from Xcode has its own bundle ID, and so its own
key and its own entry in the directory: it's another device. The app finds the
directory's group in its own entitlements at launch. Built from source or
signed ad hoc, there's no group with a team prefix, so there's no directory,
and peers are added by hand.

**Joining, refreshing and leaving.** A device lists itself when the app opens
with **Find my Macs through iCloud Keychain** on, which is the default, and
rewrites the item when it's more than a day old or the Mac's name changed.
Items more than 30 days old are trusted by nobody and shown nowhere, so a Mac
that's been sold or wiped drops out on its own. Turning the setting off
removes this device's item, and stops it trusting the directory.

**Forgetting a device** removes its item, which iCloud Keychain then removes
from every device, so none of them trusts it. The forgotten device would put
the item back the next time it refreshed, so it remembers which ID it last
listed: finding that item gone, it knows it was forgotten, turns the setting
off and says so in its window. Its owner turns it on again to rejoin. A device
that's forgotten while conflux is closed there notices at its next launch, as
long as the deletion has synced by then.

**Hand-added peers stay.** They're trusted alongside the directory, and
they're the only source where there's no directory: `conflux serve`, `swift
run`, `swift test` and ad hoc builds. A device in both is trusted while
either says so. Each device shows its endpoint ID, and each hand-added peer
list names the others. The rules are the same: only listed IDs may connect,
trust is both ways, so a peer may use this device's host and this device's
gateway uses the peer's, and with no peers, conflux starts no iroh endpoint
and contacts nothing. The device key is in the keychain for a signed build;
built from source, it's in a file only the user can read, like the gateway's
token.

**Changes while running.** The keychain sends no notice when a synced item
changes, so a running node reads the directory every 10 seconds, and at once
after this device forgets one. iCloud Keychain takes its own time to sync,
often seconds and sometimes minutes, so that's the delay that counts.
apple-iroh checks its allow list as each connection arrives, and
`apple_iroh_allow` adds to it while the endpoint runs, so a new device joins
the running mesh. It has no call to take one ID off the list or close one
peer's connection, though, and `apple_iroh_allow_none` leaves held
connections open. So a device that leaves means a new endpoint, under the
same key, with the remaining peers: their connections drop and are dialled
again, and requests in flight to them fail over like any lost host. A
directory that can't be read keeps the peers it last gave, and the window
says why it couldn't be read.

The directory is behind a `DeviceDirectory` protocol, with the keychain one
for the app and one in memory for tests, so tests need no entitlements.

### Client authorization

The gateway listens only on loopback, but any process on the Mac can reach
loopback. So the gateway issues **API tokens**, which clients send as
`Authorization: Bearer`. Early versions may allow tokenless loopback access as
an opt-in setting, so that clients that can't send a token yet still work. The
setting is labelled for what it is.

Besides the owner's token, each app the owner lets use the models gets a
token of its own. An app is known by its code signature, bundle ID and
Team ID, never by a name it gives, so an app with the same bundle ID from
another team is another app. Revoking one refuses only that app, at its next
request, without a restart, because the gateway reads the paired apps at
every request and compares a token with every one in constant time.

An app gets its token by pairing: it opens `conflux://pair` with a URL of its
own to reply to, conflux asks the owner, and the reply goes to that URL, in
that app only. conflux takes the URL as an Apple Event, which carries the
sender's audit token, so it knows which process asked, and it identifies
the app the reply would open in from that app's signature on disk. The two
have to be the same app, and that app is the one the owner is asked about,
so another app claiming a name, or registering the asking app's reply
scheme, can't get its token. Measured: the event's audit token names the
app that opened the URL, whether conflux was running or the URL launched
it. Whether the sender is an app is decided by where its executable is,
which the kernel says: the sandbox can't read code outside `/Applications`
and the system's folders, and an app whose signature can't be checked is
refused rather than taken for a command line tool. The app is never asked for a secret: on a
person's own Mac, the owner's approval is what lets it in.

Being a trusted peer (a device on the allow list) and being an authorized
client are separate questions, and the design keeps them separate. A mesh shared
between people later would need both.

## Runtimes

**llama.cpp first.** It has broad model support, GGUF quantization, Metal
acceleration, multimodal input for vision-language models, and continuous
batching across parallel sequences. It is also embeddable on iPadOS. One runtime
on every device also keeps results comparable ([Model identity](#model-identity)).

**Hosts link llama.cpp in-process**, on macOS and iPadOS alike. The trust
model keeps device IDs in iCloud Keychain, which an app gets only when it's
distributed through Apple: TestFlight or the App Store. Those apps run in the
App Sandbox, which can't start a Homebrew `llama-server`. So conflux links
the xcframework llama.cpp publishes with each release, pinned by version and
checksum, and runs models inside the app.

- Each slot gets its own llama.cpp context. The model's weights and the
  vision projector are shared, and the projector runs one image at a time.
- Requests become prompts the way llama-server builds them: the model's chat
  template, and images placed where llama.cpp would place them. Responses
  carry llama-server's `usage` and `timings`. With the same build, model and
  request at temperature 0, both runtimes give identical answers.
- `response_format` becomes a grammar for llama.cpp's grammar sampler. The
  conversion from JSON Schema isn't in the xcframework, so conflux
  reimplements llama.cpp's, rule for rule, except that it refuses `pattern`.
  llama-server also lets the model write whitespace or a fenced code block
  around the JSON, and strips them from the answer; the in-process host makes
  the model start with the JSON, so the two runtimes' structured answers can
  differ.
- What it costs: a crash inside llama.cpp takes the app down with it, and a
  context per slot doesn't batch across slots the way llama-server's
  continuous batching does. Phase 0 found extra slots add little on a base M
  chip; if Pro and Max chips show otherwise, the in-process host should batch
  too.

**`llama-server` stays as a second runtime** for the command line:
`conflux serve --runtime llama-server`. The host starts the process on a
loopback port, waits for it to load, runs the self-check, forwards requests,
and restarts it if it exits, giving up after four exits in five minutes. It's
useful for comparing the two and where crash isolation matters more than
distribution.

**Apple's on-device model** is the third runtime, through the Foundation
Models framework: the model Apple Intelligence uses, which reads text and
images from macOS 27 and iPadOS 27, conflux's floors. A device serves it
alongside its model file, as a second host, which peers' gateways see as
well ([the host protocol](#the-host-protocol)). Devices don't all run the
same model: `SystemLanguageModel.variant` says which, AFM 3 Core Advanced on
Apple's most capable chips and AFM 3 Core on others, and an app can read it
but not choose it. So the host serves it under that model's name,
`afm-3-core-advanced` or `afm-3-core`, or, for one conflux doesn't know yet,
Apple's name for it lowercased with hyphens. The two differ in size, speed
and what they answer well, so a client sees which answered, and can ask for
one. The alias
`apple-on-device` reaches every host serving Apple's model, by its
fingerprint, and by its name from a peer from before the models were told
apart, which served it as `apple-on-device`. Its owner's labels are kept
under the alias, so they last when an OS update brings another model. It runs in a
system process, so it takes none of conflux's memory. conflux can't choose
or pin it, and it changes with OS updates, so its fingerprint is the OS
build. Its guardrails decline some content, and its context is small,
4,096 tokens on macOS 27.0, images included. A request it declines or can't
fit isn't the client's fault, so the host marks it for another host, and the
gateway tries one that serves an accepted model. The client sees the
refusal, a `400` with code `content_filter` or `context_length_exceeded`,
only when there's none. Its `ModelInfo` says it filters content, so
`/v1/models` marks it `content_filter`, and the `any-unfiltered` and
`any-vision-unfiltered` aliases leave it out. A peer from before that was reported is taken to filter
content when it serves `apple-on-device`, the name it had then. `response_format` becomes a `DynamicGenerationSchema`
for its guided generation, read by the same parser as the grammar, so a
schema malformed for one runtime is malformed for both. What guided
generation can't enforce, such as `pattern`, `format` or a string's length,
is marked for another host in the same way, with code
`unsupported_by_model`. The framework's JSON loses the order of an object's
properties, so the host writes the answer itself, in the order the model
wrote it, which is the schema's.

Later candidates, each behind the same host interface:

- **MLX**: a strong option on Apple Silicon, for artifacts that run only there.

The runtime interface reports what each engine actually supports. It doesn't
pretend every engine accepts the same requests.

## Paid endpoints

> **Status: steps 1 to 4 built** ([plan.md](plan.md#paid-endpoints)): an
> endpoint host, with the presets, limits, keys and self-check, each paid
> model's **Answers** setting, a backstop by default, each endpoint's spend
> by the day, and sharing an endpoint with the owner's devices
> ([What's built](#whats-built)).

A gateway can also send requests to an OpenAI-compatible API that its owner
pays for: Amazon Bedrock, OpenRouter, or any other service with the same
API. An owner adds one for two reasons:

- **A local model refuses.** Apple's model declines some content, and a
  small model can't take a long request. A larger model in a paid service
  may answer what none of the mesh's models will.
- **The mesh is too slow or too full.** When no host in the mesh can finish
  a request inside its deadline, a paid service with capacity to spare can,
  instead of the client getting `429`.

conflux gives the owner the means to decide how much of their work goes
there, and honors what they decide: how each paid model answers, how many
requests each endpoint takes a minute and a day, and whether peers use it.
A client narrows what a request accepts, as for any model, and `any+local`
keeps a request off every paid model. conflux treats every endpoint as paid.
It can't tell whether one costs money, and the rules below cost nothing when
it doesn't.

A paid endpoint breaks two promises the rest of this document makes, and
says so wherever it's seen: the request leaves the person's devices, and
conflux can't prove which model answered.

### How a paid model answers

**A paid model is a model like any other**, with tags and one of the three
**Answers** settings ([What `any` promises](#what-any-promises)), and its
owner chooses which:

- **As a backstop**, the default. A request that names the model's exact ID
  reaches it directly. Otherwise it takes the requests whose terms it meets
  only when no other host they accept can take them in time: every other one
  declined, or would miss the deadline waiting for a slot, or none is
  serving. The mesh's own models come first, and a batch larger than they
  can finish in time spills over, within the endpoint's limits. A request
  with no deadline never spills over: it waits for the mesh.
- **Only when asked**, for a model the owner wants reached only by its ID or
  its tags.
- **Any request it meets**, for an owner who would rather use it like the
  mesh's own models, within its limits.

**The host enforces it, not just the gateway**, as for every backstop
([What `any` promises](#what-any-promises)): a request a gateway didn't
mark with `Conflux-Backstop` is declined unless it names the model's exact
ID. A gateway from before paid endpoints, which doesn't know the model costs
money, can't send it work first. Its requests are declined, cost nothing,
and go to another host.

### What an endpoint is

The owner adds an endpoint on the Mac, under the **Gateway** tab, and with a
preset fills in the rest:

| Preset | URL | Key | Added to every request |
|---|---|---|---|
| **Amazon Bedrock** | `https://bedrock-mantle.<region>.api.aws/openai/v1/chat/completions`, from the region | A Bedrock API key | `service_tier`: `flex`, `default` or `priority` |
| **OpenRouter** | `https://openrouter.ai/api/v1/chat/completions` | An OpenRouter key | `provider`, to pin which providers answer, with `require_parameters: true`, so a request goes only to providers that support every parameter it sends, `response_format` among them |
| **Custom** | Any URL | Any bearer key, or none | Whatever the owner sets |

A custom endpoint with no key, on loopback, is how conflux uses a proxy the
owner already runs, for a provider or an API conflux doesn't speak itself.
It's still treated as paid: conflux can't tell what the proxy spends.

- **The URL is the whole path**, not a base that conflux adds `/v1` to.
  Bedrock's OpenAI-compatible endpoint, Mantle, serves its catalog under
  `/openai/v1`, and `/v1` answers that the model isn't supported on that
  route.
- **Fields added to every request** are how presets differ, so a preset
  needs no code of its own: `service_tier` for Bedrock, `provider` for
  OpenRouter, anything for a custom endpoint. The owner chooses what the
  endpoint costs, so its fields win over a request's own: a request can't
  change the `service_tier` or OpenRouter's `provider` settings the owner
  set. A request's other fields are kept, as are the keys the owner didn't
  set in an object such as `provider`. `model` becomes the model's ID
  upstream.
- **The owner enables each model** the endpoint offers, never a model a
  request names. Providers moderate different content, and a request
  shouldn't reach a model just because the provider offers it. Each enabled
  model has its ID upstream, its capabilities, the largest image dimension
  worth sending, its context, whether it filters content, and tags, like
  any model's.
- **Bedrock through Mantle only, for now.** Mantle takes a bearer key and the
  OpenAI shape, so nothing is signed or translated. The classic catalog,
  which holds models Mantle doesn't, such as Qwen3-VL-235B, needs Bedrock's
  Converse API: SigV4 signing, an AWS access key, and a request translated
  each way. That's left for later, and isn't needed to reach it: a custom
  endpoint can be a proxy on loopback that speaks the OpenAI API to conflux
  and whatever the provider needs upstream.
- **Bedrock's service tier** sets the price: Flex costs half of the default
  tier, and Priority more. A model that doesn't offer the tier asked for
  refuses the request rather than billing another, and each answer says
  which tier it billed. Flex suits throughput work. The same model can be
  added twice, at two tiers.
- **Bedrock API keys come in two kinds.** Short-term keys expire within
  hours, so an endpoint needs a long-term one.

### Keys

**Each key is kept in the keychain as `ThisDeviceOnly`**, never synced, on
the Mac that added the endpoint, and readable after the first unlock, so the
gateway can use it while the Mac is locked. It's never written to a log, the
mesh log, `/health` or the window, and never sent to a peer, even for an
endpoint shared with one: an answer that echoes it has it taken out first. Built from
source, with no keychain, it's in a file only the user can read, like the
gateway's token.

### This Mac only, or shared

Each endpoint is one or the other, as its owner chooses, and starts as
**This Mac only**: only this Mac's gateway uses it.

**Shared with my devices**, it's one more host this device serves, listed in
`/conflux/0/host` after its model file and Apple's model
([The host protocol](#the-host-protocol)), its model marked `paid`. Peers'
gateways send it requests over iroh, and this Mac forwards them, so the key
never leaves it. Its rate limit and daily cap are counted here, for every
gateway together, since admission belongs to the host. Two Macs that each
add the same account and share it are two hosts with two limits, and can
spend twice as much, and the window says so beside the setting.

Sharing is off unless the owner turns it on, endpoint by endpoint, since
each request a peer sends costs the owner money. A peer's gateway sees
the model as this Mac's own gateway does, with its tags, `paid`, `remote`
and its **Answers** setting, a backstop by default, and no hardware, and
schedules it the same way: nothing sent ahead, no hedged copies, never for
`local`. The host keeps the rules too, whatever sent the request: a
backstop declines a request no gateway marked for it, and a remote model
declines one whose `model` asks for `local`, `unsuitable` with `local_only`,
at no cost.

**Only a gateway that knows paid models sees one.** A gateway from before
them reads a paid model as a model like any other, and could send it hedged
copies, each billed. So this version's gateways say `Conflux-Knows: paid` on
every request to a host, and a host lists a shared endpoint's models in
`hosts`, and answers for them, only to a gateway that says it. To any other,
the device serves its own models, as before, and not the endpoint.

**The limits reach every gateway.** A host out of requests says so in its
status, `limited_seconds` beside the reason, so each gateway waits for its
next allowed request as this Mac's does, sends the request elsewhere, or
answers `429` with `Retry-After` before the deadline. A request that
arrives just after the last allowed one is answered `busy`, with
`Conflux-Limited` saying how long until the next, so the gateway that sent
it knows at once. Busy isn't a fault, so no gateway counts the host as
failing for keeping its limits.

The endpoint is served to peers while its Mac runs the gateway and the
mesh: only a gateway serves endpoints. Sharing it, or no longer, doesn't
replace the host, so requests it's running finish, and peers hear of the
change in the next status.

An iPad runs no gateway and serves no endpoint.

### Limits

**A rate in requests per minute, and a cap on requests per day**, both set
by the owner when the endpoint is added, and changed whenever they like.
There's no unlimited setting, since the first request already costs money. A request's cost
depends on its tokens, but a count of requests is known before a request
runs, needs no prices, and can't be overshot by requests already running.
A request for `n` choices is billed as `n` completions, so it counts as `n`
requests, and one asking for more than a minute's or a day's requests is
answered `400` with `too_many_choices`.

- **The rate** is a token bucket that fills at that many requests a minute
  and holds at most a minute's worth. An empty bucket makes the host busy,
  with the time its next request is allowed, and the scheduler decides with
  that as it decides with a slot that will free: wait for it, send the
  request elsewhere, or answer `429` with `Retry-After` before the deadline.
- **The cap** pauses the host for the rest of the day, local time, saying
  "daily limit reached", in the window and in `/health`.
- **Slots** limit how many requests run at once, so a minute's requests
  aren't sent in one burst. By default they're set from the rate and the
  endpoint's typical time, so requests of that time can use the whole rate.
  The owner can set them instead.

### How a paid host is scheduled

A paid host is scheduled like this Mac's own host, with the gateway holding
its slots, with these differences:

- **No request ahead, and no hedged copies.** Neither would be free. A
  request sent ahead hides a round trip conflux doesn't need to hide, and a
  hedged copy is billed whether or not it wins.
- **Timed by its typical time.** Its answers carry token counts but not
  llama.cpp's timings, so it has no pace, as Apple's model has none
  ([Deadlines](#deadlines)).
- **The upstream's time is the request's time.** The call upstream times
  out at what's left of the request's deadline, and a client that hangs up
  closes it. Closing it stops nothing the provider has already started, and
  it may still be billed.
- **Not in the mesh's utilization or idle-with-work.** A paid host offers
  slots it isn't worth filling, and would make a saturated mesh look idle.
  Its slots aren't counted in the activity utilization is drawn from, so it
  shows no utilization of its own either, and a free slot of its never
  counts as idle with work. Its requests, tokens and times are counted like
  any host's.
- **Nothing asks whether it's up.** Every request to it is paid for, so
  conflux never sends one just to find out. It's available unless its last
  answer said otherwise.

**What its answers mean:**

| Upstream | Taken as |
|---|---|
| `200` | An answer. When the request asked for JSON in `response_format` and the answer doesn't parse, it's declined instead, `unsupported_by_model`, and goes to another host: whether a provider enforces a schema varies by model, and isn't always documented |
| `429` | Busy, never a failure. The host takes nothing more until the upstream's `Retry-After`, or for a second doubling to a minute |
| `401`, or a `403` that isn't moderation | The key was refused. The host fails, saying so, and takes nothing until its owner changes the key |
| A refusal the provider marks as moderation or a content filter | Declined, `content_filter`, as Apple's model's refusals are |
| Too long for the model | Declined, `context_length_exceeded` |
| Other `4xx` | Passed on to the client, as any runtime's |
| `5xx`, a timeout, or no answer | A failure, sent to another host, as with any host |

**A refusal written as an answer isn't seen.** A model that answers "I can't
help with that", or "no" to everything, in an ordinary `200`, has answered as
far as conflux can tell. Telling a refusal from an answer means reading the
answer, which conflux doesn't do. A backstop takes refusals a runtime
reports as one: a client that finds a refusal in an answer can send the
request again with the paid model's exact ID.

### Checking a paid model

A paid model that reads images is checked the way every host is
([Self-check](#self-check)), since a misconfigured model describes an image
it never saw as fluently over the internet as on a Mac. It's checked when
it's added, when its settings or key change, though not its **Answers**
setting, which changes nothing it checks, and not at every launch, since
each check is paid for. The result is remembered, and a model that fails
isn't served, unless its owner chooses to serve it anyway.

**A misread is the owner's to overrule.** The check asks for five random
letters and digits, and a large model can read them as a word it knows:
`NIVEAU` for `NLVEU`. It sees the image, and reads photographs well, yet
fails. So a model that answered the check and misread it offers **Serve
Anyway**, remembered with the result, so it holds at the next launch and
any change to what was checked checks it again. A refused key, an error or
no answer can't be overruled: every request would fail the same way.
**Check Again** forgets the result, and the owner's choice, and checks it
again, for a model that failed or one served anyway.

### What an answer says

**A paid model's ID is its endpoint's name, a slash, and its ID upstream**,
such as `bedrock/google.gemma-4-31b` or
`openrouter/google/gemma-3-27b-it`. The endpoint's name is the owner's,
the preset's by default. So a paid model never shares an ID with a model
the mesh runs itself, which [Model identity](#model-identity) needs: the
same name can mean another quantization, or another model altogether.

**Its fingerprint is what the provider says, and conflux can't check it.** It
starts `remote:` so a client can tell it from one conflux computed, then the
endpoint's name, the model the answer names, and the provider's own
`system_fingerprint` when it sends one. OpenRouter can send the same model
to different providers, running different quantizations, so its
fingerprint names the provider that answered, and pinning one, with
`provider`'s `order` and `allow_fallbacks: false`, keeps results
comparable. A Bedrock answer names the model, with its version.

`/v1/models` marks each paid model `paid: true`, and a host serving one
reports no hardware. An answer from a paid model set as a backstop says
why it went there, in `Conflux-Backstop`: `declined`, `deadline` or
`unavailable`.

### What's built

Steps 1 to 4 of [the plan](plan.md#paid-endpoints), steps 1 and 2 first:

- **An `Endpoint`, saved with the node's other settings**: its name,
  preset, whole URL, fields, rate, daily cap, optional slots, This Mac only,
  whether it takes a key, and its enabled models. `conflux serve` reads the
  same from `--endpoints <file>`, where a preset fills in what's left out.
- **An `EndpointHost` for each enabled model**, on the Mac only. It replaces
  `model`, merges the endpoint's fields over the request's own, objects
  included, so a request's `provider` keeps its own keys and can't undo the
  owner's `require_parameters`, sends the
  key as a bearer token, and times the call out at what's left of the
  deadline. It maps answers as the table above says, and reports its model
  `paid` and `remote`, with no hardware.
- **Answers for each paid model**, `answers` on each `EndpointModel`:
  `backstop` when it's left out, `any` or `asked` when its owner says, in
  the editor beside its tags, or in the file `conflux serve --endpoints`
  reads. An unknown value is refused, not guessed at. A paid model is then
  matched as any other: `ModelChoice.place`, the same backstop rules and
  reasons, `Conflux-Backstop`, and `backstopRefusal`, so a request for its
  tag that no gateway marked is declined, `backstop_only`, and costs
  nothing. Its exact ID reaches it whatever its setting. `local` is never
  met by a remote model, so `any+local` gets the mesh's refusal. A request
  with no deadline never overflows to it.
- **Never sent ahead, never hedged, not counted as the mesh's capacity.**
  The scheduler sends a paid host no request ahead and no hedged copy, even
  one that pulls work as a peer's host does, records none of its slots in
  the activity utilization comes from, and never counts it idle with work.
- **What a request needs narrows a paid model as any other**:
  one its owner says reads no images takes no request that sends one, even
  by its exact ID. It's taken to accept tools and every schema keyword, as
  a peer that lists nothing is, and an answer that doesn't parse as the JSON
  asked for is declined, so it goes to another host.
- **Limits.** A `RequestBudget` per endpoint, shared by its models: the
  bucket and the cap, from an injected clock in tests. The day's count is
  kept between launches. A host out of requests is `limited(until:)`, a
  state any host can report: the scheduler waits for it as for a slot that
  frees then, reading it again at that time, or, when even the soonest
  limited host couldn't finish inside the deadline and no other host could
  take the request, answers `429` with `Retry-After` at once. A wait of a
  minute or less shows as Busy, a longer one, such as the daily cap, as
  Paused, saying why. Slots are worked out from the rate and the host's
  typical time, ten seconds until one completes, for each model, unless the
  owner sets them.
- **Keys** in the keychain as a generic password, device only, readable
  after first unlock; with `conflux serve`, in a `key_file` only the user
  can read, refused otherwise. A key prints as `<key>`, and an answer that
  echoes it is redacted before it's logged or passed on.
- **The self-check**, run when a model is added or its settings or key
  change, and remembered against a hash of the URL, fields, model settings
  and key. A failure that wasn't the model's, no answer or `429`, isn't
  remembered, and the check runs again five minutes later.

Step 3, [spend](#spend):

- **One `EndpointSpend` for each endpoint and day**, in the node's
  `EndpointUsage`, which `EndpointLimits` adds to: a request taken, each
  answer's `Billed` tokens and tier, and a request that never came back. A
  serial writer saves the newest to `endpoint-usage.json`, off the lock
  that reading it takes.
- **`spend` on a host**, nil but for an `EndpointHost`, which
  `HostSnapshot` carries to `/health` and the window.

Step 4, [sharing](#this-mac-only-or-shared):

- **Sharing**, `this_mac_only` on each `Endpoint`, true unless its owner
  turns on **Share with my devices** in the editor, or writes `false` in the
  file `conflux serve --endpoints` reads. The node lists each shared
  model's host in `hosts`, after its own, and announces the change; the
  model, its key and its limits stay in the one `EndpointHost`, so a
  peer's requests run through `Scheduler.run` into the same
  `EndpointLimits` as this Mac's, `n` choices counted as `n`.
- **Limits in the host protocol**: `limited_seconds` in the status, and
  `Conflux-Limited` on a completion's answer, which a peer's `RemoteHost`
  reads as `limited(until:)`, so its scheduler treats the host as this
  Mac's does. A request refused by the limits reaches the peer as `busy`
  with `Retry-After` until the next allowed request.
- **The host keeps the rules**: no request held for a paid host, even one
  marked `Conflux-Prefetch`, and a remote model declines a body asking for
  `local`. A paid model's status reports no hardware.
- **`Conflux-Knows: paid`** on every status request, completion and cancel
  from this version's `RemoteHost`. Without it, the host service leaves its
  paid hosts out of `hosts` and answers for them as for a host it doesn't
  serve.
- **Keys** taken out of every answer that echoes one, a `200` included,
  before it goes to a client, a log or a peer: as sent, with `/` escaped as
  `\/`, and, in a JSON answer, in any string written with other escapes,
  `\uXXXX` included, which is read as JSON to find them.

### Spend

`/health` shows, for each paid host, its rate, its daily cap and the
requests it has used today, the tokens read and written, and the requests
billed at each service tier, as the provider reported it. The window shows
the same under each endpoint. Dollars aren't tracked yet: they need prices,
which Bedrock doesn't send. Tokens undercount a model that reasons before it
answers, such as Gemma 4: its reasoning is billed as written tokens, and
Chat Completions doesn't return it.

- **Counted for the endpoint, by the day**, as the cap is: its models share
  one tally, which starts again at local midnight and is kept between
  launches with the day's count of requests, in `endpoint-usage.json`.
  Each request adds to it, so an endpoint the owner edits while a request
  is running still counts what that request spends. Saving it never holds
  up reading it.
- **Counted on the Mac that holds the key.** A shared endpoint's requests
  from every gateway are forwarded, and counted, there. A peer's gateway
  shows its host with no `spend`.
- **Tokens and tiers are the provider's word**, read from each answer's
  `usage` and `service_tier`, top level or inside `usage`, whatever conflux
  then makes of the answer: one it declines, or can't read, was still
  billed. A streamed answer's are read from its chunks, `usage` from the
  last that carries one, as a request with `stream_options.include_usage`
  gets. The gateway doesn't stream yet, so only fields the owner adds ask
  for a stream. A tier is the one the answer names, which needn't be the
  one asked for, and counts a request for `n` choices as `n`. A provider
  that names more than eight tiers in a day has the rest counted as
  `other`.
- **An answer that names no tokens** is counted as `without_usage`, so a
  shortfall against the provider's count says why, and so is a request
  sent that never came back: one that timed out, was cancelled when its
  client hung up, or lost its connection. Either may have been billed. An
  error that names no tokens is taken as unbilled.
- **The self-check's requests count**, since they're paid for too.

## Expectations

These are rough estimates, to be replaced by measurements:

- **Batching on one device** can multiply that device's throughput, because
  generating tokens is limited by memory bandwidth. Reading the image is limited
  by compute and benefits less. There, the image's token count is the main
  lever.
- **More devices** add roughly in proportion to their memory bandwidth for
  generation, and their GPU compute for image reading. Throttling on fanless
  devices reduces that.
- The two multiply: each host batches, and there are more hosts.

## Open questions

- **Slot counts** for each device class and model, and how quickly slots should
  drop as devices heat up. Phase 0 measures this.
- **Header names** for the deadline and the preference list. The ones in
  [clients.md](clients.md) are provisional.
- **Discovery without internet.** Whether apple-iroh's local-network discovery
  is enough for a LAN-only mesh when the internet is down.
- **Meshes shared between people**: trust beyond one Apple Account.
- **A remote endpoint's facts.** Whether its context and image support come
  from the endpoint, or the owner enters them, which would break the rule
  that facts are read, never set ([What `any` promises](#what-any-promises)).
- **Refusals written as answers.** A model that refuses in an ordinary answer
  isn't sent to another host, or to a backstop, because conflux doesn't read
  answers ([Paid endpoints](#paid-endpoints)).
