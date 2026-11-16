pragma circom 2.2.0;
bus B() {
    signal a;
    if (1 == 1) { signal b; }
}
template T() {
    signal input x;
    return 1;
}
component main = T();
