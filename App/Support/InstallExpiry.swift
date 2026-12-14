import Foundation
import UserNotifications

/// Con un Apple ID gratuito l'app smette di funzionare dopo 7 giorni: leggiamo la data dal profilo
/// di installazione e mandiamo un promemoria il giorno prima.
enum InstallExpiry {
    static let notificationID = "install-expiry"

    /// `nil` nel simulatore o se il profilo non si legge.
    static let date: Date? = {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url)
        else { return nil }
        return AppGroup.plist(fromProfile: data)?["ExpirationDate"] as? Date
    }()

    /// Un giorno prima della scadenza; se cadrebbe di notte, la sera precedente alle 20.
    static func reminderDate(for expiry: Date, calendar: Calendar = .current) -> Date {
        let dayBefore = expiry.addingTimeInterval(-24 * 3600)
        guard calendar.component(.hour, from: dayBefore) < 9,
              let evening = calendar.date(bySettingHour: 20, minute: 0, second: 0,
                                          of: dayBefore.addingTimeInterval(-24 * 3600))
        else { return dayBefore }
        return evening
    }

    /// Programma il promemoria (sostituisce quello precedente). La prima volta iOS chiede il permesso.
    static func scheduleReminder(now: Date = Date()) async {
        guard let expiry = date else { return }
        let reminder = reminderDate(for: expiry)
        guard reminder > now else { return }
        let center = UNUserNotificationCenter.current()
        guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }

        let content = UNMutableNotificationContent()
        content.title = "Lyrics sta per scadere"
        content.body = "Scade \(expiry.formatted(.dateTime.weekday(.wide).hour().minute())). Reinstallala dal PC con iloader per continuare a usarla."
        content.sound = .default
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: reminder.timeIntervalSince(now), repeats: false)
        try? await center.add(UNNotificationRequest(identifier: notificationID, content: content, trigger: trigger))
    }
}
