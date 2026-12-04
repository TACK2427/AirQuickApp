import Foundation
import os
#if canImport(UIKit) && !AIRQUICK_APP_EXTENSION
import UIKit
import BackgroundTasks
#endif

private let backgroundLog = OSLog(subsystem: "com.yyyywaiwai.AirQuickApp", category: "background")
private func logBackground(_ message: String, type: OSLogType = .default) {
    os_log("%{public}@", log: backgroundLog, type: type, message)
}

protocol AirQuickBackgroundExecuting: AnyObject {
    var onExpiration: (() -> Void)? { get set }
    var isRunning: Bool { get }
    func begin()
    func update(progress: Double)
    func end(success: Bool)
}

#if AIRQUICK_APP_EXTENSION
private final class ExpiringActivityToken {
    private let condition = NSCondition()
    private var finished = false

    func waitUntilDone() {
        condition.lock()
        while !finished {
            condition.wait()
        }
        condition.unlock()
    }

    func finish() {
        condition.lock()
        finished = true
        condition.broadcast()
        condition.unlock()
    }
}
#endif

/// One foreground-initiated transfer session, owned by the main queue.
final class AirQuickBackgroundTask: AirQuickBackgroundExecuting {
    static let shared = AirQuickBackgroundTask()
    var onExpiration: (() -> Void)?
    private var generation: UUID?
    private var progress = 0.0
    #if AIRQUICK_APP_EXTENSION
    private var expiringToken: ExpiringActivityToken?
    #elseif canImport(UIKit)
    private let prefix = (Bundle.main.bundleIdentifier ?? "com.yyyywaiwai.AirQuickApp") + ".transfer"
    private var requestIdentifier: String?
    private var continuedTask: BGTask?
    private var legacyTask: UIBackgroundTaskIdentifier = .invalid
    private var loggedProgressBucket = -1
    #endif

    var isRunning: Bool {
        #if AIRQUICK_APP_EXTENSION
        return expiringToken != nil
        #elseif canImport(UIKit)
        return legacyTask != .invalid || continuedTask != nil
        #else
        return false
        #endif
    }

    #if canImport(UIKit) && !AIRQUICK_APP_EXTENSION
    @available(iOS 26.0, *)
    private func register(_ identifier: String) -> Bool {
        // Continued-processing handlers may register at submission; exact IDs avoid wildcard launch ambiguity.
        return BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { [weak self] task in
            guard let self, let continued = task as? BGContinuedProcessingTask,
                  task.identifier == self.requestIdentifier, let generation = self.generation else {
                task.setTaskCompleted(success: false)
                return
            }
            self.continuedTask = continued
            self.loggedProgressBucket = -1
            logBackground("AirQuickApp: background stage=continued_started app_state=\(UIApplication.shared.applicationState.rawValue)")
            continued.expirationHandler = { [weak self] in
                DispatchQueue.main.async { self?.expire(generation) }
            }
            continued.progress.totalUnitCount = 1000
            self.update(progress: self.progress)
            self.endLegacyTask()
        }
    }
    #endif

    func begin() {
        precondition(Thread.isMainThread)
        guard generation == nil else { return }
        let generation = UUID()
        self.generation = generation
        progress = 0
        #if AIRQUICK_APP_EXTENSION
        let token = ExpiringActivityToken()
        expiringToken = token
        logBackground("AirQuickApp: background stage=extension_begin")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            ProcessInfo.processInfo.performExpiringActivity(withReason: "AirQuick transfer") { expired in
                if expired {
                    logBackground("AirQuickApp: background stage=extension_expire", type: .error)
                    DispatchQueue.main.async { self?.expire(generation) }
                    token.finish()
                    return
                }
                token.waitUntilDone()
            }
        }
        #elseif canImport(UIKit)
        loggedProgressBucket = -1
        // Cover scheduler launch latency and provide finite grace if continued processing is denied.
        legacyTask = UIApplication.shared.beginBackgroundTask(withName: "AirQuick transfer") { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.legacyTask != .invalid else { return }
                self.expire(generation)
            }
        }
        logBackground("AirQuickApp: background stage=begin legacy=\(legacyTask != .invalid ? 1 : 0) app_state=\(UIApplication.shared.applicationState.rawValue)")
        if #available(iOS 26.0, *) {
            let identifier = prefix + "." + generation.uuidString
            guard register(identifier) else {
                logBackground("AirQuickApp: background stage=register result=failure", type: .error)
                return
            }
            requestIdentifier = identifier
            let request = BGContinuedProcessingTaskRequest(identifier: identifier,
                title: NSLocalizedString("background_transfer_title", comment: ""),
                subtitle: NSLocalizedString("background_transfer_subtitle", comment: ""))
            request.strategy = .fail
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let completion: (Error?) -> Void = { error in
                    DispatchQueue.main.async {
                        guard let self, self.generation == generation else {
                            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
                            return
                        }
                        if let error {
                            self.requestIdentifier = nil
                            let error = error as NSError
                            logBackground("AirQuickApp: background stage=submit result=failure error_domain=\(error.domain) error_code=\(error.code) legacy=\(self.legacyTask != .invalid ? 1 : 0)", type: .error)
                        } else {
                            logBackground("AirQuickApp: background stage=submit result=success")
                        }
                    }
                }
                if #available(iOS 27.0, *) {
                    do { try BGTaskScheduler.shared.submit(request); completion(nil) }
                    catch { completion(error) }
                } else {
                    do { try BGTaskScheduler.shared.submit(request); completion(nil) }
                    catch { completion(error) }
                }
                                                             catch { completion(error) }
            }
        }
        #endif
    }

    func update(progress: Double) {
        precondition(Thread.isMainThread)
        guard progress.isFinite else { return }
        self.progress = min(1, max(0, progress))
        #if canImport(UIKit) && !AIRQUICK_APP_EXTENSION
        let bucket = Int(self.progress * 10)
        if bucket != loggedProgressBucket {
            loggedProgressBucket = bucket
            logBackground("AirQuickApp: background stage=progress percent=\(bucket * 10) continued=\(continuedTask != nil ? 1 : 0) legacy=\(legacyTask != .invalid ? 1 : 0) app_state=\(UIApplication.shared.applicationState.rawValue)")
        }
        if #available(iOS 26.0, *), let task = continuedTask as? BGContinuedProcessingTask {
            task.progress.completedUnitCount = Int64(self.progress * 1000)
        }
        #endif
    }

    func end(success: Bool) {
        precondition(Thread.isMainThread)
        #if AIRQUICK_APP_EXTENSION
        if generation != nil {
            logBackground("AirQuickApp: background stage=extension_end success=\(success ? 1 : 0) progress=\(progress)")
        }
        generation = nil
        expiringToken?.finish()
        expiringToken = nil
        #elseif canImport(UIKit)
        if generation != nil {
            logBackground("AirQuickApp: background stage=end success=\(success ? 1 : 0) continued=\(continuedTask != nil ? 1 : 0) legacy=\(legacyTask != .invalid ? 1 : 0) progress=\(progress) app_state=\(UIApplication.shared.applicationState.rawValue)")
        }
        generation = nil
        if let identifier = requestIdentifier {
            requestIdentifier = nil
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
        }
        if let task = continuedTask {
            continuedTask = nil
            task.expirationHandler = nil
            if success, #available(iOS 26.0, *), let continued = task as? BGContinuedProcessingTask {
                continued.progress.completedUnitCount = continued.progress.totalUnitCount
            }
            task.setTaskCompleted(success: success)
        }
        endLegacyTask()
        #else
        generation = nil
        #endif
    }

    private func expire(_ generation: UUID) {
        guard self.generation == generation else { return }
        #if canImport(UIKit) && !AIRQUICK_APP_EXTENSION
        logBackground("AirQuickApp: background stage=expire continued=\(continuedTask != nil ? 1 : 0) legacy=\(legacyTask != .invalid ? 1 : 0) progress=\(progress) app_state=\(UIApplication.shared.applicationState.rawValue)", type: .error)
        #endif
        onExpiration?()
        end(success: false)
    }

    #if canImport(UIKit) && !AIRQUICK_APP_EXTENSION
    private func endLegacyTask() {
        guard legacyTask != .invalid else { return }
        let task = legacyTask
        legacyTask = .invalid
        UIApplication.shared.endBackgroundTask(task)
    }
    #endif
}
