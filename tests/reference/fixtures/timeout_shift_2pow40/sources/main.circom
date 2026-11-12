pragma circom 2.2.3;

// B04 probe without a reference outcome: a compile-time shift by 2^40.
template TimeoutShift() {
    signal input x;
    signal output o;
    o <== (3 << 1099511627776) * x;
}

component main = TimeoutShift();
