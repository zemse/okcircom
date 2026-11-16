pragma circom 2.2.0;
bus B() {
    signal a;
    log(1);
}
template T() {
    signal input x;
    var v[2];
    v = x;
}
component main = T();
