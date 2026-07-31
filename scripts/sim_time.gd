class_name SimTime
extends RefCounted

## The tick length, stated once. Anything converting between
## seconds and ticks reads it from here.

const TICKS_PER_SECOND: float = 60.0
const DT: float = 1.0 / TICKS_PER_SECOND
