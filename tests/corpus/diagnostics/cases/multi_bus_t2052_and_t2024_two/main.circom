pragma circom 2.2.0;
bus B() {
    log(1);
}
template T() {
    signal input x;
    return 1;
}
template U() {
    return 2;
}
component main = T();
