pragma circom 2.2.3;
template T(c) {
    signal input a;
    signal output o;
    log(c[0]);
    assert(c[0] == 2);
    o <== a;
}
component main = T([1, 2]);
