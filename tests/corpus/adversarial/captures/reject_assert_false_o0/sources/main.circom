pragma circom 2.2.3;

template AssertFalse(n) {
    signal input a;
    signal output o;
    assert(n < 2);
    o <== a * n;
}

component main = AssertFalse(3);
