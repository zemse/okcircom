pragma circom 2.2.3;
template T() {
    signal input a;
    var x[3];
    x = [1, 2];
    var y[2];
    y = [1, 2, 3];
    assert(0 == 1);
    assert(1 == 2);
}
component main = T();
