pragma circom 2.2.0;
bus A() {
    signal a;
    log(1);
}
bus B() {
    signal b;
    assert(1);
}
template T() {
    signal input x;
}
component main = T();
