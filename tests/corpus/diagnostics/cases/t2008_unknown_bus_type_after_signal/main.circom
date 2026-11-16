pragma circom 2.2.3;
template T(m) {
    signal input y;
    var acc[m];
    y acc[m];
}
component main = T(2);
