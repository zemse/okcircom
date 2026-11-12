pragma circom 2.2.3;

// B04 probe without a reference outcome: a compile-time shift by 2^32.
template TimeoutShift() {
    signal input x;
    signal output o;
    o <== (3 << 4294967296) * x;
}

component main = TimeoutShift();
