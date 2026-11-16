pragma circom 2.2.3;
template y() {
    signal input a;
}
template T(m) {
    y acc[m];
}
component main = T(2);
