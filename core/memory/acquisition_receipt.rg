-- One address word carries an existing acquisition permission through
-- ordinary moves. Reading the number cannot recreate that permission.
-- Discarding an unspent permission never releases physical storage.
_AcquisitionReceipt := (.address: UIntNative)

_discard_acquisition := (.self: $&_AcquisitionReceipt) -> () {}

implement Deinit#(_AcquisitionReceipt) (.deinit = _discard_acquisition)
