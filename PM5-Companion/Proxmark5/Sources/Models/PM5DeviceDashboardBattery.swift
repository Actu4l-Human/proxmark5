import Foundation

enum PM5BatteryAnalytics {
    static func hasValidCharge(_ battery: PM5Battery) -> Bool {
        battery.isPresent && battery.gaugeOK && (0...100).contains(battery.chargePercent)
    }

    static func capacityHealthPercent(_ battery: PM5Battery) -> Int? {
        guard hasValidCharge(battery), battery.fullCapacityMilliampHours > 0,
              battery.designCapacityMilliampHours > 0 else { return nil }
        let percent = battery.fullCapacityMilliampHours * 100 / battery.designCapacityMilliampHours
        // Reviewed firmware computes this ratio, but only has one byte to report it.
        return percent == battery.healthPercent ? percent : nil
    }

    static func remainingMinutes(_ battery: PM5Battery) -> Int? {
        // +mA is charging; -mA is discharge. A nearly idle sample gives a misleading estimate.
        guard hasValidCharge(battery), battery.chargePercent > 0,
              battery.chargingState == 0, battery.chargerFault == 0, battery.currentMilliamps <= -10,
              battery.remainingMilliampHours > 0,
              battery.remainingMilliampHours <= battery.fullCapacityMilliampHours else { return nil }
        return max(1, Int((Double(battery.remainingMilliampHours) * 60 / Double(-battery.currentMilliamps)).rounded()))
    }
}
