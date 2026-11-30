import Combine
import SwiftUI

/// The value types `StableAppStorage` reads and writes: the property-list
/// scalars the app keeps under keys that contain a period.
protocol StableAppStorageValue: Hashable {}
extension Bool: StableAppStorageValue {}
extension Int: StableAppStorageValue {}
extension Double: StableAppStorageValue {}
extension String: StableAppStorageValue {}
extension Data: StableAppStorageValue {}

/// `@AppStorage` for a key that contains a period.
///
/// SwiftUI cannot observe such a key on its own, so `@AppStorage` reports it
/// as changed on every `UserDefaults` change, whatever key was written. A
/// window writes its frame to `UserDefaults` on every step of a resize, and
/// each of those writes re-evaluated the app's scene body and the whole
/// window with it. This wrapper reads the same key and publishes only a
/// value that differs from the one it holds.
@propertyWrapper
struct StableAppStorage<Value: StableAppStorageValue>: DynamicProperty {
    @ObservedObject private var observer: StableDefaultsObserver<Value>

    init(wrappedValue: Value, _ key: String, store: UserDefaults? = nil) {
        observer = StableDefaultsRegistry.observer(
            key: key,
            defaultValue: wrappedValue,
            store: store ?? .standard
        )
    }

    var wrappedValue: Value {
        get { observer.value }
        nonmutating set { observer.write(newValue) }
    }

    var projectedValue: Binding<Value> {
        Binding(get: { observer.value }, set: { observer.write($0) })
    }
}

/// One key's value, published when it changes and not when another key does.
final class StableDefaultsObserver<Value: StableAppStorageValue>: ObservableObject, StableDefaultsRefreshing {
    @Published private(set) var value: Value

    private let key: String
    private let defaultValue: Value
    let store: UserDefaults

    fileprivate init(key: String, defaultValue: Value, store: UserDefaults) {
        self.key = key
        self.defaultValue = defaultValue
        self.store = store
        value = Self.read(key: key, defaultValue: defaultValue, store: store)
    }

    func write(_ newValue: Value) {
        store.set(newValue, forKey: key)
        refresh()
    }

    func refresh() {
        let current = Self.read(key: key, defaultValue: defaultValue, store: store)
        if current != value {
            value = current
        }
    }

    private static func read(key: String, defaultValue: Value, store: UserDefaults) -> Value {
        store.object(forKey: key) as? Value ?? defaultValue
    }
}

protocol StableDefaultsRefreshing: AnyObject {
    var store: UserDefaults { get }
    func refresh()
}

/// Hands every use of a key the same observer and refreshes them all from a
/// single `UserDefaults` notification.
enum StableDefaultsRegistry {
    private struct Identity: Hashable {
        let store: ObjectIdentifier
        let key: String
        let valueType: ObjectIdentifier
        let defaultValue: AnyHashable
    }

    private static let lock = NSLock()
    // Observers live for the life of the process: the keys are a fixed set.
    nonisolated(unsafe) private static var observers: [Identity: StableDefaultsRefreshing] = [:]
    nonisolated(unsafe) private static var notificationToken: NSObjectProtocol?

    static func observer<Value: StableAppStorageValue>(
        key: String,
        defaultValue: Value,
        store: UserDefaults
    ) -> StableDefaultsObserver<Value> {
        lock.lock()
        defer { lock.unlock() }
        // The default is part of the identity: two declarations of one key
        // with different defaults must not read each other's. So is the
        // type, because `AnyHashable(0)` equals `AnyHashable(0.0)`.
        let identity = Identity(
            store: ObjectIdentifier(store),
            key: key,
            valueType: ObjectIdentifier(Value.self),
            defaultValue: AnyHashable(defaultValue)
        )
        if let existing = observers[identity] as? StableDefaultsObserver<Value> {
            return existing
        }
        let created = StableDefaultsObserver(key: key, defaultValue: defaultValue, store: store)
        observers[identity] = created
        if notificationToken == nil {
            notificationToken = NotificationCenter.default.addObserver(
                forName: UserDefaults.didChangeNotification,
                object: nil,
                queue: nil
            ) { notification in
                let changed = notification.object as? UserDefaults
                // The notification arrives on the thread that wrote, and the
                // observers publish to views.
                if Thread.isMainThread {
                    refreshAll(in: changed)
                } else {
                    DispatchQueue.main.async { refreshAll(in: changed) }
                }
            }
        }
        return created
    }

    private static func refreshAll(in changed: UserDefaults?) {
        lock.lock()
        let current = Array(observers.values)
        lock.unlock()
        for observer in current where changed == nil || observer.store === changed {
            observer.refresh()
        }
    }
}
