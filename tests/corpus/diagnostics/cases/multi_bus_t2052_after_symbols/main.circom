pragma circom 2.2.0;
bus B() {
    signal a;
    assert(1 == 1);
}
template T() {
    signal input x;
    y <== x;
}
component main = T();
