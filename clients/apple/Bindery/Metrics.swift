import BinderyKit
import Foundation
import MetricKit

/// Takes the reports iOS and macOS make about the app — about once a day what it used, and
/// soon after the fact when it crashed, hung, or ran away with the processor.
///
/// `MXMetricManager` rather than the newer `MetricManager`, which needs iOS 27.
nonisolated final class Metrics: NSObject, MXMetricManagerSubscriber {
    private let report: @Sendable ([DiagnosticEvent]) -> Void

    init(report: @escaping @Sendable ([DiagnosticEvent]) -> Void) {
        self.report = report
        super.init()
        MXMetricManager.shared.add(self)
    }

    func didReceive(_ payloads: [MXMetricPayload]) { report(payloads.map(Self.day)) }
    func didReceive(_ payloads: [MXDiagnosticPayload]) { report(payloads.flatMap(Self.faults)) }

    // ------------------------------------------------------------------ what it used

    private static func day(_ payload: MXMetricPayload) -> DiagnosticEvent {
        let time = payload.applicationTimeMetrics
        let network = payload.networkTransferMetrics
        let launch = payload.applicationLaunchMetrics
        let hangs = payload.applicationResponsivenessMetrics?.histogrammedApplicationHangTime
        let front = payload.applicationExitMetrics?.foregroundExitData
        let back = payload.applicationExitMetrics?.backgroundExitData

        var fields: [String: DiagnosticValue?] = [
            "app_version": .string(payload.latestApplicationVersion),
            "begin": .string(payload.timeStampBegin.formatted(.iso8601)),
            "end": .string(payload.timeStampEnd.formatted(.iso8601)),
            "foreground_seconds": seconds(time?.cumulativeForegroundTime),
            "background_seconds": seconds(time?.cumulativeBackgroundTime),
            "cpu_seconds": seconds(payload.cpuMetrics?.cumulativeCPUTime),
            "gpu_seconds": seconds(payload.gpuMetrics?.cumulativeGPUTime),
            "pixel_luminance": payload.displayMetrics?.averagePixelLuminance.flatMap { .rounded($0.averageMeasurement.value) },
            "peak_memory_mb": megabytes(payload.memoryMetrics?.peakMemoryUsage),
            "suspended_memory_mb": megabytes(payload.memoryMetrics?.averageSuspendedMemory.averageMeasurement),
            "disk_written_mb": megabytes(payload.diskIOMetrics?.cumulativeLogicalWrites),
            "wifi_down_mb": megabytes(network?.cumulativeWifiDownload),
            "wifi_up_mb": megabytes(network?.cumulativeWifiUpload),
            "cellular_down_mb": megabytes(network?.cumulativeCellularDownload),
            "cellular_up_mb": megabytes(network?.cumulativeCellularUpload),
        ]
        fields.merge(histogram("launch", launch?.histogrammedTimeToFirstDraw)) { own, _ in own }
        fields.merge(histogram("resume", launch?.histogrammedApplicationResumeTime)) { own, _ in own }
        fields.merge(histogram("hang", hangs)) { own, _ in own }
        fields.merge([
            "exits_memory": front.map { .int($0.cumulativeMemoryResourceLimitExitCount) },
            "exits_crash": front.map { .int($0.cumulativeBadAccessExitCount + $0.cumulativeAbnormalExitCount + $0.cumulativeIllegalInstructionExitCount) },
            "exits_watchdog": front.map { .int($0.cumulativeAppWatchdogExitCount) },
            "background_exits_memory": back.map { .int($0.cumulativeMemoryResourceLimitExitCount + $0.cumulativeMemoryPressureExitCount) },
            "background_exits_cpu": back.map { .int($0.cumulativeCPUResourceLimitExitCount) },
            "background_exits_crash": back.map { .int($0.cumulativeBadAccessExitCount + $0.cumulativeAbnormalExitCount + $0.cumulativeIllegalInstructionExitCount) },
            "background_exits_watchdog": back.map { .int($0.cumulativeAppWatchdogExitCount) },
            "background_exits_task_timeout": back.map { .int($0.cumulativeBackgroundTaskAssertionTimeoutExitCount) },
        ]) { own, _ in own }
        return DiagnosticEvent("metrics", at: payload.timeStampEnd, fields)
    }

    private static func seconds(_ time: Measurement<UnitDuration>?) -> DiagnosticValue? {
        time.flatMap { .rounded($0.converted(to: .seconds).value) }
    }

    private static func megabytes(_ size: Measurement<UnitInformationStorage>?) -> DiagnosticValue? {
        size.flatMap { .rounded($0.converted(to: .megabytes).value) }
    }

    /// How many, and how long in all, taking each as the middle of its bucket.
    private static func histogram(_ name: String, _ histogram: MXHistogram<UnitDuration>?) -> [String: DiagnosticValue?] {
        guard let histogram else { return [:] }
        var count = 0, total = 0.0
        for case let bucket as MXHistogramBucket<UnitDuration> in histogram.bucketEnumerator {
            let middle = (bucket.bucketStart.converted(to: .seconds).value + bucket.bucketEnd.converted(to: .seconds).value) / 2
            count += bucket.bucketCount
            total += middle * Double(bucket.bucketCount)
        }
        return ["\(name)_count": .int(count), "\(name)_seconds": .rounded(total)]
    }

    // ------------------------------------------------------------------ what went wrong

    private static func faults(_ payload: MXDiagnosticPayload) -> [DiagnosticEvent] {
        func fault(_ name: String, _ diagnostic: MXDiagnostic, _ stack: MXCallStackTree, _ fields: [String: DiagnosticValue?]) -> DiagnosticEvent {
            let path = CallStack.heaviest(stack.jsonRepresentation())
            return DiagnosticEvent(name, at: payload.timeStampEnd, fields.merging([
                "app_version": .string(diagnostic.applicationVersion),
                "app_build": .string(diagnostic.metaData.applicationBuildVersion),
                "stack": path.map { .string($0.frames) },
                "images": path.map { .string($0.images) },
            ]) { own, _ in own })
        }

        let crashes = (payload.crashDiagnostics ?? []).map {
            // An exception's own message is left out: it can quote what it choked on.
            fault("crash", $0, $0.callStackTree, [
                "exception": $0.exceptionReason.map { .string($0.exceptionName) },
                "exception_type": $0.exceptionType.map { .int($0.intValue) },
                "exception_code": $0.exceptionCode.map { .int($0.intValue) },
                "signal": $0.signal.map { .int($0.intValue) },
                "termination": $0.terminationReason.map { .string($0) },
            ])
        }
        let hangs = (payload.hangDiagnostics ?? []).map {
            fault("hang", $0, $0.callStackTree, ["seconds": seconds($0.hangDuration)])
        }
        let cpu = (payload.cpuExceptionDiagnostics ?? []).map {
            fault("cpu_exception", $0, $0.callStackTree, ["cpu_seconds": seconds($0.totalCPUTime), "seconds": seconds($0.totalSampledTime)])
        }
        let disk = (payload.diskWriteExceptionDiagnostics ?? []).map {
            fault("disk_exception", $0, $0.callStackTree, ["written_mb": megabytes($0.totalWritesCaused)])
        }
        return crashes + hangs + cpu + disk
    }
}

extension DiagnosticsLog {
    /// The app's own, saying what kind of device this is and nothing of whose.
    static func standard(enabled: Bool) -> DiagnosticsLog {
        let info = Bundle.main.infoDictionary
        let system = ProcessInfo.processInfo.operatingSystemVersion
        #if os(iOS)
        let (service, os, key) = ("bindery-ios", "iOS", "hw.machine")
        #else
        let (service, os, key) = ("bindery-mac", "macOS", "hw.model")
        #endif
        var size = 0
        sysctlbyname(key, nil, &size, nil, 0)
        var model = [UInt8](repeating: 0, count: size)
        sysctlbyname(key, &model, &size, nil, 0)

        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return DiagnosticsLog(file: support.appending(path: "Bindery/diagnostics.json"), enabled: enabled, resource: [
            "service.name": service,
            "service.version": "\(info?["CFBundleShortVersionString"] ?? "?") (\(info?["CFBundleVersion"] ?? "?"))",
            "device.model.identifier": String(decoding: model.prefix { $0 != 0 }, as: UTF8.self),
            "os.name": os,
            "os.version": "\(system.majorVersion).\(system.minorVersion).\(system.patchVersion)",
        ])
    }
}
