pragma circom 2.2.0;
bus B(n) {
    signal a;
    signal b[a];
}
function f(n) {
    var x = n;
    var arr[x];
    return 0;
}
template T() {
    signal input x;
}
component main = T();
