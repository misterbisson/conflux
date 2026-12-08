# Changelog

## [0.16.1](https://github.com/misterbisson/conflux/compare/v0.16.0...v0.16.1) (2026-12-08)


### Bug Fixes

* let the owner serve a paid model that misread its check, or check it again ([39a1bff](https://github.com/misterbisson/conflux/commit/39a1bfffe250cf61dcc462c249afb96a06625181))

## [0.16.0](https://github.com/misterbisson/conflux/compare/v0.15.0...v0.16.0) (2026-12-08)


### Features

* let a model answer as a backstop, taking requests only when no other model can ([#145](https://github.com/misterbisson/conflux/issues/145)) ([9ff3a70](https://github.com/misterbisson/conflux/commit/9ff3a7023836643602e153b6d28f9f5e77a47d3a))
* let a paid model answer as a backstop by default, never for a request that asks for local ([#147](https://github.com/misterbisson/conflux/issues/147)) ([caf9a90](https://github.com/misterbisson/conflux/commit/caf9a90ad0a5bc9b6992ac4c0aeb2aedb36c6ac2))
* list each group in /v1/models with its members and what all of them guarantee ([#148](https://github.com/misterbisson/conflux/issues/148)) ([cfd1306](https://github.com/misterbisson/conflux/commit/cfd1306e95377d05e6e12f137aaa2f1d36c5224b))
* reach a paid OpenAI-compatible endpoint's models by exact ID, within a rate and daily cap ([#143](https://github.com/misterbisson/conflux/issues/143)) ([53a745f](https://github.com/misterbisson/conflux/commit/53a745f76e661e314c16d9e02ed34088654158ef))
* send a request only to models that can take what it sends, with 400 at once when none can ([#142](https://github.com/misterbisson/conflux/issues/142)) ([3421c50](https://github.com/misterbisson/conflux/commit/3421c504c153f372e159888fa9a331855ca80349))
* share a paid endpoint with your devices, its key and limits kept on the Mac that holds them ([#149](https://github.com/misterbisson/conflux/issues/149)) ([9d50bc4](https://github.com/misterbisson/conflux/commit/9d50bc41cab0b89361830a0632a819632ade0c44))
* show each paid endpoint's requests, tokens and billed tiers today, in /health and the window ([#150](https://github.com/misterbisson/conflux/issues/150)) ([403570d](https://github.com/misterbisson/conflux/commit/403570d240b37041d400b8f3a8e2c463273fd3f5))


### Bug Fixes

* keep a shared paid endpoint from older gateways, and redact a key echoed with JSON escapes ([#152](https://github.com/misterbisson/conflux/issues/152)) ([25d637d](https://github.com/misterbisson/conflux/commit/25d637ddb543bc9832e4fd1949fc3dac5aed7b33))
* let a paid endpoint's own fields win over a request's, and count n choices as n requests ([#146](https://github.com/misterbisson/conflux/issues/146)) ([3028d11](https://github.com/misterbisson/conflux/commit/3028d112e3820ad0aeb2d226810e98a3b569eae1))
* match each host on its own model in groups, and keep members out of service for now ([#151](https://github.com/misterbisson/conflux/issues/151)) ([dcb824d](https://github.com/misterbisson/conflux/commit/dcb824d0a2756c872a3d08d1894c03ac6dd364df))

## [0.15.0](https://github.com/misterbisson/conflux/compare/v0.14.0...v0.15.0) (2026-11-18)


### ⚠ BREAKING CHANGES

* responses, refusals and `Conflux-Declined` now name Apple's model as `afm-3-core-advanced` or `afm-3-core` instead of `apple-on-device`, and `/v1/models` lists it under that ID, with `apple-on-device` as an alias. Requests for `apple-on-device` work as before. A client that compares a response's `model` to `apple-on-device` has to accept the new names.

### Features

* ask for the work a request needs, with model tags and models that answer only when asked for ([#131](https://github.com/misterbisson/conflux/issues/131)) ([69c007c](https://github.com/misterbisson/conflux/commit/69c007c2a86e45f6cc5376ffd91a3ffd71ac1f7b))
* expect a request to take time by its size, so slow models take short ones on tight deadlines ([#134](https://github.com/misterbisson/conflux/issues/134)) ([7083126](https://github.com/misterbisson/conflux/commit/708312610058c910f23109ecf5b2be1b2d2a68c8))
* serve Apple's on-device model as the one each device runs, afm-3-core-advanced or afm-3-core ([#138](https://github.com/misterbisson/conflux/issues/138)) ([60bcfa7](https://github.com/misterbisson/conflux/commit/60bcfa7981df501936b99226cc2f684f96f45091))
* serve Gemma 4 models in the app ([#130](https://github.com/misterbisson/conflux/issues/130)) ([acb584d](https://github.com/misterbisson/conflux/commit/acb584dabdaca54a8604c33674e9174f2ee3565b))
* suggest context, slots and tags for the models conflux knows ([#133](https://github.com/misterbisson/conflux/issues/133)) ([f084cd3](https://github.com/misterbisson/conflux/commit/f084cd3275d4ea8ccb869237ef0c853524af85a8))


### Bug Fixes

* call the Heat tile's box Keep cool instead of Cool down ([#136](https://github.com/misterbisson/conflux/issues/136)) ([271c8e3](https://github.com/misterbisson/conflux/commit/271c8e3aed8d94a81977f5f1f52a338035ec3b5d))
* count peers on the iPad as the Mac does, not Macs ([#137](https://github.com/misterbisson/conflux/issues/137)) ([6755da1](https://github.com/misterbisson/conflux/commit/6755da13c204d1d42389cfe54afd38828a402fed))
* tell apps on the Mac when an app is paired or revoked, or the token setting changes ([#135](https://github.com/misterbisson/conflux/issues/135)) ([d52d8d9](https://github.com/misterbisson/conflux/commit/d52d8d97f058ec445cd6efa92b82a553f6c6c34b))

## [0.14.0](https://github.com/misterbisson/conflux/compare/v0.13.0...v0.14.0) (2026-11-17)


### Features

* give each paired app a gateway token of its own, with Revoke in the window ([#121](https://github.com/misterbisson/conflux/issues/121)) ([36a6837](https://github.com/misterbisson/conflux/commit/36a683717ff8f42a45e08844708ce8f647dac1be))
* let apps on the Mac pair with conflux through conflux://pair, with the owner's approval ([#123](https://github.com/misterbisson/conflux/issues/123)) ([463781d](https://github.com/misterbisson/conflux/commit/463781dbc7604189eb2dd12c8d0e8147fe4907b8))
* tell apps on the Mac when the gateway changes, with a distributed notification ([#125](https://github.com/misterbisson/conflux/issues/125)) ([bcb566f](https://github.com/misterbisson/conflux/commit/bcb566fb4c84396dd8e861c3a4c474fa63f94c95))


### Bug Fixes

* answer busy, not deadline passed, when a peer with no free slot answers late ([#127](https://github.com/misterbisson/conflux/issues/127)) ([c5667c1](https://github.com/misterbisson/conflux/commit/c5667c1afa62296e426070d9d139709d5f529e5c))
* give a request one more try when its host's model fails it and no other host can take it ([#119](https://github.com/misterbisson/conflux/issues/119)) ([e64073a](https://github.com/misterbisson/conflux/commit/e64073a1f36e2fe458e383b3a6eeabd5a9ee25b4))
* **ipad:** remove the screen lock, which crashed the app ([#122](https://github.com/misterbisson/conflux/issues/122)) ([b43ff92](https://github.com/misterbisson/conflux/commit/b43ff9218ef39fcff0cf75a113387fbd0908d56c))

## [0.13.0](https://github.com/misterbisson/conflux/compare/v0.12.0...v0.13.0) (2026-11-15)


### Features

* add an any-unfiltered alias, for any model that filters no content ([#109](https://github.com/misterbisson/conflux/issues/109)) ([b361dcb](https://github.com/misterbisson/conflux/commit/b361dcb3799bf51b3f436deda5a594e35c1e23d0))
* give the iPad Models and Mesh tabs, the Mac's serving controls, and keep its chosen model ([#113](https://github.com/misterbisson/conflux/issues/113)) ([8485855](https://github.com/misterbisson/conflux/commit/8485855daf64a3eb76f78717249417b7a1f92fed))
* keep a log of what happened to the mesh, and print it with conflux log ([#114](https://github.com/misterbisson/conflux/issues/114)) ([9b78fca](https://github.com/misterbisson/conflux/commit/9b78fca43d6aa7b97e59036090916dbfd91d21e7))
* resume serving at launch, and stay in the background when another app opens conflux ([#111](https://github.com/misterbisson/conflux/issues/111)) ([6b2ba8b](https://github.com/misterbisson/conflux/commit/6b2ba8b625e7de90f15cb30e9fb0eff8106ea233))
* show why each host last failed, and when, in the window and /health ([#117](https://github.com/misterbisson/conflux/issues/117)) ([ef63e98](https://github.com/misterbisson/conflux/commit/ef63e983f0678a3e326caf840f7ca39f7f04592b))
* split the Mac window into Models, Mesh and Gateway tabs ([#112](https://github.com/misterbisson/conflux/issues/112)) ([cfa3953](https://github.com/misterbisson/conflux/commit/cfa395338c02c207e4b9a8312098ee54ba6f78c7))


### Bug Fixes

* drain the Mac's gateway too, so a drained Mac can stop without cutting off clients' requests ([#106](https://github.com/misterbisson/conflux/issues/106)) ([fd32755](https://github.com/misterbisson/conflux/commit/fd327557500c4bc4d2e0ac61c78aa9e6a62fe9de))
* keep the Mac awake while it serves, so idle sleep doesn't cut requests off ([#115](https://github.com/misterbisson/conflux/issues/115)) ([70ab2d9](https://github.com/misterbisson/conflux/commit/70ab2d9c5410b9e3f3a222b25c2ef3c2a43c6507))

## [0.12.0](https://github.com/misterbisson/conflux/compare/v0.11.0...v0.12.0) (2026-11-15)


### Features

* add an any-vision-unfiltered alias, and mark models that filter content in /v1/models ([#105](https://github.com/misterbisson/conflux/issues/105)) ([af94a15](https://github.com/misterbisson/conflux/commit/af94a1542c1673d049168b6623987b1085f29c37))
* count requests a model declines, and name those models in the response ([#100](https://github.com/misterbisson/conflux/issues/100)) ([d34b727](https://github.com/misterbisson/conflux/commit/d34b7272be57f9dd7358162df67ba9e619763aaa))
* **ipad:** lock the screen while serving, unlocked with the passcode, Face ID or Touch ID ([#103](https://github.com/misterbisson/conflux/issues/103)) ([83bb216](https://github.com/misterbisson/conflux/commit/83bb216883281802ed9fc899b6fd562359d8f4db))


### Bug Fixes

* Apple's model's slots change while conflux runs, as a custom model's do ([#101](https://github.com/misterbisson/conflux/issues/101)) ([62e5041](https://github.com/misterbisson/conflux/commit/62e5041b6d1c4a5215f3463adb7fc8f3b2282cb0))

## [0.11.0](https://github.com/misterbisson/conflux/compare/v0.10.0...v0.11.0) (2026-11-14)


### Features

* **monitoring:** show utilization, wait times and failures per host, and keep counts on rejoin ([#99](https://github.com/misterbisson/conflux/issues/99)) ([761b626](https://github.com/misterbisson/conflux/commit/761b626ac0d109a62c5de5c236a1cc41abf9b01b))
* serve Apple's model from an iPad, and turn each model on or off while serving ([#93](https://github.com/misterbisson/conflux/issues/93)) ([cad0b3a](https://github.com/misterbisson/conflux/commit/cad0b3a5c803a22c2f6f1177ead10adb704f9c31))
* show one model's hosts in the activity chart ([#96](https://github.com/misterbisson/conflux/issues/96)) ([964726b](https://github.com/misterbisson/conflux/commit/964726bd79cb22e757142c3b52dc81c203184cff))


### Bug Fixes

* a host whose self-check was interrupted no longer stays Failed ([#98](https://github.com/misterbisson/conflux/issues/98)) ([e5375a9](https://github.com/misterbisson/conflux/commit/e5375a9f5e1957f81cd16299bf37024e5190c1b6))
* an iPad reloads its model after memory relief, and a paused peer isn't counted as not answering ([#97](https://github.com/misterbisson/conflux/issues/97)) ([11ccec1](https://github.com/misterbisson/conflux/commit/11ccec15fdc703993a7c8cf0e0f0387596c3a352))
* count all of a peer's models in its mesh row, and show every host in the chart's legend ([#95](https://github.com/misterbisson/conflux/issues/95)) ([6b4c85a](https://github.com/misterbisson/conflux/commit/6b4c85ab24a08cc2b378556afa1843594132fcf6))

## [0.10.0](https://github.com/misterbisson/conflux/compare/v0.9.0...v0.10.0) (2026-11-14)


### Features

* Apple's on-device model answers in a response_format schema ([#91](https://github.com/misterbisson/conflux/issues/91)) ([4234da1](https://github.com/misterbisson/conflux/commit/4234da1c885d06fb24fd0653b0a2e7172862a1c6))
* let a mesh's gateways use Apple's model on a device that also serves a model file ([#90](https://github.com/misterbisson/conflux/issues/90)) ([ed7466a](https://github.com/misterbisson/conflux/commit/ed7466ab625c91d4b1e2260f66001d632cfc3045))

## [0.9.0](https://github.com/misterbisson/conflux/compare/v0.8.0...v0.9.0) (2026-11-14)


### Features

* change a Mac's slots while it serves, down to none ([#83](https://github.com/misterbisson/conflux/issues/83)) ([a93011d](https://github.com/misterbisson/conflux/commit/a93011df0a56d9a27156eb2f3dd106b1b2031c67))
* rest a device's models while its heat is serious, with a Cool down box ([#87](https://github.com/misterbisson/conflux/issues/87)) ([7bd6c64](https://github.com/misterbisson/conflux/commit/7bd6c641ebdf94825e88a4fb86707daa104b7409))
* show each host's chip, GPU cores and memory ([#86](https://github.com/misterbisson/conflux/issues/86)) ([5eacd53](https://github.com/misterbisson/conflux/commit/5eacd535befaa34834390b9e51e200bbafbc9a09))


### Bug Fixes

* free a model's memory when the device runs short, instead of being ended by iPadOS ([#89](https://github.com/misterbisson/conflux/issues/89)) ([96ca521](https://github.com/misterbisson/conflux/commit/96ca521e1567f32794436ff10f5ca0ac5e673f18))
* **ipad:** say a model file is missing when it has been deleted, not "not connected" ([#80](https://github.com/misterbisson/conflux/issues/80)) ([e01a549](https://github.com/misterbisson/conflux/commit/e01a54911fcf4b795d7b20146924593bcb35fc86))
* send a request to the quickest free host, not the one that joined first ([#84](https://github.com/misterbisson/conflux/issues/84)) ([544494e](https://github.com/misterbisson/conflux/commit/544494e7641f8baedc48401f3430f5338ebf2386))

## [0.8.0](https://github.com/misterbisson/conflux/compare/v0.7.0...v0.8.0) (2026-11-13)


### Features

* a Mac offers the model it serves to the devices it trusts ([#78](https://github.com/misterbisson/conflux/issues/78)) ([057a226](https://github.com/misterbisson/conflux/commit/057a22637095a1f297a434e3fb243c571d5fcace))
* chart requests, tokens, memory and heat over the last hour or day ([#73](https://github.com/misterbisson/conflux/issues/73)) ([c6257bb](https://github.com/misterbisson/conflux/commit/c6257bb5b80489b20bb7ab3fd8af937c49a5b99b))
* **ipad:** open models from Files and other apps, and use them in place ([#72](https://github.com/misterbisson/conflux/issues/72)) ([8cae412](https://github.com/misterbisson/conflux/commit/8cae4123dabdceb5533b39b9c171a80e051a5bec))
* **ipad:** pull a model and its projector from a Mac in the mesh ([#79](https://github.com/misterbisson/conflux/issues/79)) ([872d7b3](https://github.com/misterbisson/conflux/commit/872d7b373fd6b29524a9db7c155698f1e0e2aee9))
* **ipad:** say which models will likely fit before loading them ([#77](https://github.com/misterbisson/conflux/issues/77)) ([6f45b58](https://github.com/misterbisson/conflux/commit/6f45b587392af1cedaea0b63a7563b2c68963926))
* tell projectors from models by what's in the file, and suggest the one that fits ([#76](https://github.com/misterbisson/conflux/issues/76)) ([5eff6ba](https://github.com/misterbisson/conflux/commit/5eff6ba1c17097774995a337b17af931a7910612))


### Bug Fixes

* stop a request when its client closes the connection ([#71](https://github.com/misterbisson/conflux/issues/71)) ([5fa09fa](https://github.com/misterbisson/conflux/commit/5fa09fa4fa0c950b97b466902b880357ab7b9cbc))

## [0.7.0](https://github.com/misterbisson/conflux/compare/v0.6.1...v0.7.0) (2026-11-13)


### Features

* show the same status on the Mac and the iPad, and bring the Mac's recent fixes to the iPad ([#63](https://github.com/misterbisson/conflux/issues/63)) ([bead08e](https://github.com/misterbisson/conflux/commit/bead08e0e6aef762e2e96ca3cd27f37a86ccb871))


### Bug Fixes

* **gateway:** a refusal names the model that refused ([#65](https://github.com/misterbisson/conflux/issues/65)) ([3de0419](https://github.com/misterbisson/conflux/commit/3de04195455daf08d18a1f84cb172fdfad55ccda))
* **ipad:** shorten the host socket's path so the iPad's mesh starts ([#62](https://github.com/misterbisson/conflux/issues/62)) ([522951d](https://github.com/misterbisson/conflux/commit/522951da4b29e35773139956aee9cfb192db4267))
* **self-check:** count two swapped letters as one mistake ([#61](https://github.com/misterbisson/conflux/issues/61)) ([ec10858](https://github.com/misterbisson/conflux/commit/ec10858d3e7e854ff84cb9e62228e00cc74ca4d7))
* separate pairing by hand from the device list, and show mesh errors in red ([#66](https://github.com/misterbisson/conflux/issues/66)) ([d1dbc10](https://github.com/misterbisson/conflux/commit/d1dbc10e7ac3c8374e47ffb8b5a37d55c45d15d3))

## [0.6.1](https://github.com/misterbisson/conflux/compare/v0.6.0...v0.6.1) (2026-11-13)


### Bug Fixes

* stop keep-alive connections from holding every request they've carried ([#59](https://github.com/misterbisson/conflux/issues/59)) ([3d49e12](https://github.com/misterbisson/conflux/commit/3d49e12e931c7313c6a2abc183ddabc6758d2137))

## [0.6.0](https://github.com/misterbisson/conflux/compare/v0.5.0...v0.6.0) (2026-11-12)


### Features

* **ipad:** serve the iPad's model to the Macs' gateways ([#57](https://github.com/misterbisson/conflux/issues/57)) ([2acd678](https://github.com/misterbisson/conflux/commit/2acd678bf2492edc735996b65d7069b2ee646c94))

## [0.5.0](https://github.com/misterbisson/conflux/compare/v0.4.3...v0.5.0) (2026-11-12)


### Features

* show the app's version and build in its window ([#45](https://github.com/misterbisson/conflux/issues/45)) ([340bf40](https://github.com/misterbisson/conflux/commit/340bf40753ecb952c06539219a2ef5238a8ba405))


### Bug Fixes

* ask before stopping while requests are running ([#51](https://github.com/misterbisson/conflux/issues/51)) ([1b1f38e](https://github.com/misterbisson/conflux/commit/1b1f38e5898b6e78e62660964de36e8801c45971))
* choose context and image sizes from a list instead of stepping ([#47](https://github.com/misterbisson/conflux/issues/47)) ([6daba6a](https://github.com/misterbisson/conflux/commit/6daba6a34d624592663aa33651af90cfa25c0f93))
* explain slots in the app instead of pointing at a repository file ([#49](https://github.com/misterbisson/conflux/issues/49)) ([1568d3a](https://github.com/misterbisson/conflux/commit/1568d3a09c458ae0006b9ffae5b29b5c77040fb8))
* name peers the same way in Monitoring as in Mesh ([#50](https://github.com/misterbisson/conflux/issues/50)) ([0c472fb](https://github.com/misterbisson/conflux/commit/0c472fb46a3a2fef544a926e7c1bb4873e558cf2))
* open one conflux window, not several ([#48](https://github.com/misterbisson/conflux/issues/48)) ([83f7cab](https://github.com/misterbisson/conflux/commit/83f7cabb9e8d2fe41175788d0c1452e6ce8f9ee8))
* say why settings are locked while conflux runs ([#53](https://github.com/misterbisson/conflux/issues/53)) ([0043b38](https://github.com/misterbisson/conflux/commit/0043b38df46988b4038ab541bb77d1ddcc877dfa))
* show when a Copy button has copied ([#52](https://github.com/misterbisson/conflux/issues/52)) ([bccd111](https://github.com/misterbisson/conflux/commit/bccd111c911bcfcc169be2bc9ae8a8b530cfd86e))

## [0.4.3](https://github.com/misterbisson/conflux/compare/v0.4.2...v0.4.3) (2026-11-11)


### Bug Fixes

* stop the app crashing when a request waits for a slot ([#43](https://github.com/misterbisson/conflux/issues/43)) ([56f4a29](https://github.com/misterbisson/conflux/commit/56f4a29df8b9189771672e21db6c3467844cd677))

## [0.4.2](https://github.com/misterbisson/conflux/compare/v0.4.1...v0.4.2) (2026-11-09)


### Bug Fixes

* remove the long download retries added during GitHub's outage ([#42](https://github.com/misterbisson/conflux/issues/42)) ([490e2f2](https://github.com/misterbisson/conflux/commit/490e2f27a2a78cd49e833d915f1d619a3beb1338))


### Documentation

* say how a change only Xcode Cloud can test gets released ([#40](https://github.com/misterbisson/conflux/issues/40)) ([bbce5ba](https://github.com/misterbisson/conflux/commit/bbce5ba8a5b2f2b8f1060a0717e2170d9546db5b))

## [0.4.1](https://github.com/misterbisson/conflux/compare/v0.4.0...v0.4.1) (2026-11-09)


### Bug Fixes

* follow response_format's JSON schema when the app runs the model ([#35](https://github.com/misterbisson/conflux/issues/35)) ([cf2e8e8](https://github.com/misterbisson/conflux/commit/cf2e8e89bc26ee1677f4d292f77607ad61436d2b))

## [0.4.0](https://github.com/misterbisson/conflux/compare/v0.3.0...v0.4.0) (2026-11-08)


### ⚠ BREAKING CHANGES

* conflux now needs macOS 27 or iPadOS 27. It no longer installs on macOS 15 to 26 or iPadOS 18 to 26.

### Features

* serve Apple's on-device model alongside the model file, and send what it declines elsewhere ([#31](https://github.com/misterbisson/conflux/issues/31)) ([3ca1aa3](https://github.com/misterbisson/conflux/commit/3ca1aa3569aec77f86c5b829999f81eaa672bc40))


### Build System

* require macOS 27 and iPadOS 27, the first to read images with Apple's on-device model ([#30](https://github.com/misterbisson/conflux/issues/30)) ([6a3d829](https://github.com/misterbisson/conflux/commit/6a3d8294e2d20bf514a300bd2454e7bf577402a8))

## [0.3.0](https://github.com/misterbisson/conflux/compare/v0.2.0...v0.3.0) (2026-11-08)


### Features

* **app:** include a small starter model, so a first request works before choosing one ([#29](https://github.com/misterbisson/conflux/issues/29)) ([f41d232](https://github.com/misterbisson/conflux/commit/f41d232281d8183025d1ba51fac7343eb0be3408))
* **ipad:** add an iPad build of the app that checks whether a model fits ([#25](https://github.com/misterbisson/conflux/issues/25)) ([aef5b87](https://github.com/misterbisson/conflux/commit/aef5b87711c0fac16794a8a139c24740de76c1ca))

## [0.2.0](https://github.com/misterbisson/conflux/compare/v0.1.2...v0.2.0) (2026-11-08)


### Features

* **gateway:** count throughput, failures and idle-with-work per host and for the mesh ([#19](https://github.com/misterbisson/conflux/issues/19)) ([83259c2](https://github.com/misterbisson/conflux/commit/83259c2f4b57f263c9cd83954a658590a35a5500))
* **mesh:** find the user's other Macs through iCloud Keychain ([#20](https://github.com/misterbisson/conflux/issues/20)) ([1c3d997](https://github.com/misterbisson/conflux/commit/1c3d9979e2c7c836bd488223bf05f8d263d84b0e))
* **scheduler:** hedge stragglers at the tail onto idle hosts, and cancel the copy that loses ([#22](https://github.com/misterbisson/conflux/issues/22)) ([4c51e1e](https://github.com/misterbisson/conflux/commit/4c51e1e1703640a5f86f5b34a28a7b5bc9b337b9))
* **scheduler:** hosts say when a slot frees, and fast hosts take one request ahead ([#21](https://github.com/misterbisson/conflux/issues/21)) ([5d24c34](https://github.com/misterbisson/conflux/commit/5d24c3494f1042e8f7d95541475a8af7b5908f30))
* serve hosts to peers over iroh ([#16](https://github.com/misterbisson/conflux/issues/16)) ([b35e95c](https://github.com/misterbisson/conflux/commit/b35e95c8110959b6a09b08dcab0eaf1e7e8faca8))


### Bug Fixes

* **app:** ship llama.cpp's licences in the About window ([#17](https://github.com/misterbisson/conflux/issues/17)) ([7fd937a](https://github.com/misterbisson/conflux/commit/7fd937af34bc311bcf868559f6d0131c6aef4ee3))

## [0.1.2](https://github.com/misterbisson/conflux/compare/v0.1.1...v0.1.2) (2026-11-08)


### Bug Fixes

* **app:** keep access to chosen model files across launches ([#13](https://github.com/misterbisson/conflux/issues/13)) ([17375bc](https://github.com/misterbisson/conflux/commit/17375bcdbb077f40a65722609e194416b9bc8a18))

## [0.1.1](https://github.com/misterbisson/conflux/compare/v0.1.0...v0.1.1) (2026-11-08)


### Bug Fixes

* keep Xcode Cloud building when CI_TEAM_ID isn't a Team ID ([#11](https://github.com/misterbisson/conflux/issues/11)) ([390e854](https://github.com/misterbisson/conflux/commit/390e85400b824213b471f28d7f66746302598d15))

## 0.1.0 (2026-11-08)


### Features

* **app:** build the Mac app for TestFlight with Xcode Cloud ([#5](https://github.com/misterbisson/conflux/issues/5)) ([85f34ce](https://github.com/misterbisson/conflux/commit/85f34ce7fcaed27cbfeafef9d1f874b7e3475987))
* **bench:** add the Phase 0 benchmark and CI ([#2](https://github.com/misterbisson/conflux/issues/2)) ([78d951a](https://github.com/misterbisson/conflux/commit/78d951a013409b368be6e4df440f341c4b07bb8c))
* run models in-process with llama.cpp ([#4](https://github.com/misterbisson/conflux/issues/4)) ([171c715](https://github.com/misterbisson/conflux/commit/171c715f8cb02992e81af2bcc441369a46a8665c))
* serve a model on one Mac through an OpenAI-compatible gateway ([#3](https://github.com/misterbisson/conflux/issues/3)) ([e727a27](https://github.com/misterbisson/conflux/commit/e727a2764b5d42b1da451cda424061f901d9fee6))


### Bug Fixes

* **app:** add a privacy manifest and check the export-compliance answer ([#6](https://github.com/misterbisson/conflux/issues/6)) ([3d3727d](https://github.com/misterbisson/conflux/commit/3d3727de5c35ed2b917b66ffb147b6d1e0101122))


### Documentation

* correct the Xcode Cloud setup steps ([#7](https://github.com/misterbisson/conflux/issues/7)) ([a04acba](https://github.com/misterbisson/conflux/commit/a04acba7a2ec38534e0de56cdfc6f5e88254d970))
* document the design, client requirements and plan ([#1](https://github.com/misterbisson/conflux/issues/1)) ([41eda98](https://github.com/misterbisson/conflux/commit/41eda98875661cac072d8cc2c8107c94a9e82924))


### Continuous Integration

* tag releases with release-please and check commit messages ([#8](https://github.com/misterbisson/conflux/issues/8)) ([45b524f](https://github.com/misterbisson/conflux/commit/45b524fc6a1a4f2c4f2c785320807b00e0234c2f))
