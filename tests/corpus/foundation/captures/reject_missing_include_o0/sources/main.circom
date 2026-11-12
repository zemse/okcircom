pragma circom 2.2.3;

include "absent.circom";

template RejectMissingInclude() {
    signal input a;
    signal output o;
    o <== a * a;
}

component main = RejectMissingInclude();
