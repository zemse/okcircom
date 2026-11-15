pragma circom 2.2.3;
include "a.circom";

template custom G() {
    signal input a;
    signal output o;
    o <-- a;
}
