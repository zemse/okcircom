pragma circom 2.2.3;

// A signal array assigned a shorter inline array: signals need the exact length.
template RejectArraySignalSmaller() {
    signal input a;
    signal input b;
    signal output o[3];
    o <== [a, b];
}

component main = RejectArraySignalSmaller();
