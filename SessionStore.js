.pragma library
.import "StoreCore.js" as StoreCore

// Singleton state store shared across every mounted Omasshd bar widget
// (multi-monitor safe: one probe timer and one notification per transition).
var shared = StoreCore.createStore()
