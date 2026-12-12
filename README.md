# Crypto Pairs Mac

A macOS watchlist and desktop widget for cryptocurrency and ETF prices. Requires macOS 14 or later and Xcode 27 to build. The app runs without iCloud, a backend server, API keys, or third-party dependencies.

## App and widget

The main window shows the selected quote and its 24-hour chart. Use the sidebar to search for pairs. Right-click a pair to edit, remove, or move it. Press ⌘R to refresh prices and ⌘, to open Settings.

The medium widget shows up to four pairs with sparklines. The large widget highlights the first pair and its chart, followed by up to four more pairs. Each size keeps its own page. The arrows switch pages using cached data, and clicking a row opens that pair in the app. The timestamp next to the refresh button shows the earliest successful check among the visible quotes.

WidgetKit manages the desktop appearance, including transparency and tinting. In full-color mode, the widget uses a blue-green gradient, with green and red for price increases and decreases. The arrows also indicate direction in tinted mode.

## Quotes, charts, and power use

- The default watchlist includes ETH/USD, NEAR/USD, NEAR/ETH, and VWCE/EUR. Add cryptocurrency pairs from the Kraken market catalog.
- Kraken quotes use the direct active market when available, then the inverse market, then a cross rate through USD. Calculations use `Decimal`. Prices display up to six decimal places, with trailing zeros trimmed. Very small nonzero values use scientific notation.
- Kraken ticker requests are batched by unique market, up to 50 markets per request. A rate limiter shared by the app and widget leaves at least two seconds between requests. The minimum refresh interval accounts for the number of batches and one history request. Failures trigger backoff, and the app honors `Retry-After`.
- Cryptocurrency charts use five-minute OHLC candles for the past 24 hours. A missing candle breaks the line and hides the 24-hour change. History becomes eligible for refresh at the next UTC five-minute boundary. The app displays saved prices while it loads history, prioritizing the selected pair.
- The VWCE.DE quote in EUR comes from Yahoo's chart endpoint. Checks run at most once every 30 minutes across the app, manual refreshes, and the widget. Yahoo does not guarantee availability for this endpoint. The app keeps the latest successful quote and timestamp if a request fails, Yahoo rate-limits it, or the response contains an older market timestamp.
- While the window is active, Kraken follows the refresh interval in Settings and Yahoo follows its own schedule. If the watchlist contains only the ETF, the configured interval can extend the pause beyond 30 minutes. Manual mode stops automatic quote and chart loading. When the window becomes inactive, new polling stops. An in-progress Yahoo check can still finish and save its result. In Low Power Mode, Kraken's minimum interval is 60 seconds.
- The widget displays cached quotes and schedules when to hide stale charts. Its refresh button fetches quotes and, when needed, the Kraken catalog. WidgetKit controls when updated data appears. The widget runs no automatic network polling.
- The calculator converts amounts in either direction using the last saved price, excluding fees. Entering an amount or selecting a point on the chart does not recalculate the entire pair view.
- In automatic mode, opening a pair loads only the missing history. Failed history requests honor the saved retry delay.
- The widget decodes candle histories only for the markets on its current page. It joins each pair’s candles once and reuses the result for future timeline entries. The refresh button leaves history loading to the app.

The quote color shows the change since the previous successful check. The chart color shows the change over the displayed period. The ETF displays the time the app received the quote and the market quote timestamp separately. ETF price history is currently unavailable.

## Language

Choose English or Russian in Settings. English is the default. The app and widget share the saved preference. Translation resources are in `Localization/Translations.xcstrings`.

## Build and install

Open `CryptoPairsMac.xcodeproj`, select the `CryptoPairs` scheme, and choose My Mac as the run destination.

For a signed build, copy `.env.example` to `.env` at the project root and fill in your Apple Team ID, bundle ID, and App Group. Xcode reads these settings from `.env`, which Git ignores. The app and widget use the same App Group. The widget adds `.widget` to the app's bundle ID.

Build and run static analysis without code signing:

```sh
xcodebuild -project CryptoPairsMac.xcodeproj -scheme CryptoPairs \
  -configuration Release -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath /tmp/cryptopairs-mac-build CODE_SIGNING_ALLOWED=NO build analyze
```

The app and widget use App Sandbox with outgoing network access. To add the widget, open the signed app once, then right-click the desktop and choose **Edit Widgets** → **Crypto Pairs Mac**. Both medium and large sizes are available.

The app and widget store pairs and settings in the `CryptoPairs` subdirectory of their shared container. Writes are atomic and protected by file locking. Keep the same signing identifiers and App Group when building an update.

The initial snapshot loads off the main thread. The app reuses decoded catalog and history data only while the file contents match. When saving a single history, it reuses unchanged JSON entries from its last write. Each write still replaces the entire file atomically. Malformed quote, catalog, history and page caches can be rebuilt. Settings and request budgets are never silently reset after a decoding error.

## Regression checks

From the project root, run the checks for scheduling, chart coverage, quote routing, widget pagination, language persistence, cache recovery and concurrent writes. The second executable uses local HTTP fixtures to exercise provider errors, rate limits, manual mode, cancellation and reactivation. Both use temporary directories.

```sh
checks=$(mktemp -d)
xcrun swiftc Localization/Translations.swift Shared/Models.swift Shared/SharedStore.swift Shared/PriceChart.swift \
  Tests/SharedRegressionChecks.swift -o "$checks/shared-regression-checks"
"$checks/shared-regression-checks"
xcrun swiftc -strict-concurrency=complete -warnings-as-errors Localization/Translations.swift Shared/*.swift \
  CryptoPairsApp/PriceStore.swift Tests/RefreshRegressionChecks.swift -o "$checks/refresh-regression-checks"
"$checks/refresh-regression-checks"
```

To verify the bundled translations, pass the path to the built `CryptoPairs.app` and the path to its embedded `CryptoPairsWidget.appex` as arguments.

## Local performance checks

Run the optimized benchmark on a synthetic catalog of 1,336 markets and a watchlist of 100 pairs with 289 samples each. It reports median and p95 timings without network delays or UI rendering. Cold reads create a new store. Warm reads and saves reuse one store. The optional stress loop checks 1,000 quote updates and samples resident memory every 100 iterations.

```sh
checks=$(mktemp -d)
xcrun swiftc -O Localization/Translations.swift Shared/Models.swift Shared/SharedStore.swift \
  Tests/PerformanceChecks.swift -o "$checks/performance-checks"
"$checks/performance-checks" --stress
```

## References

- [App Groups on macOS](https://developer.apple.com/documentation/xcode/accessing-app-group-containers)
- [WidgetKit appearance and Liquid Glass](https://developer.apple.com/documentation/WidgetKit/optimizing-your-widget-for-accented-rendering-mode-and-liquid-glass)
- [Add widgets on Mac](https://support.apple.com/en-gb/guide/mac-help/mchl52be5da5/mac)
- [Kraken API](https://docs.kraken.com/api-reference/market-data/get-ticker-information)
