pragma circom 2.2.3;

// A signal array assigned a longer inline array.
template RejectArraySignalLarger() {
    signal input a;
    signal output o[2];
    o <== [a, a, a];
}

component main = RejectArraySignalLarger();
