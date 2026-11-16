pragma circom 2.2.3;
template T(m) {
    signal input x;
    var acc[m];
    y acc[m];
    signal output o;
    o <== x;
}
component main = T(2);
