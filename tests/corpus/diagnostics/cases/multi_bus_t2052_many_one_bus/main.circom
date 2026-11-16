pragma circom 2.2.0;
bus B() {
    signal a;
    if (1 == 1) { signal b; }
    while (0 == 1) { }
    a === 1;
    log(2);
    assert(1);
    return 3;
    signal input c;
    var v;
    component k;
}
template T() {
    signal input x;
}
component main = T();
