pragma circom 2.2.0;
bus B() {
    signal a;
    log(1);
}
function f(x) {
    if (x == 0) { return 1; }
}
template T() {
    signal input x;
}
component main = T();
