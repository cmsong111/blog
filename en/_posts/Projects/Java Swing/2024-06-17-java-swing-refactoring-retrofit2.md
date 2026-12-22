---
title: "Replacing repeated Swing HTTP code with Retrofit 2"
description: "Move a Swing restaurant app from repeated Apache HttpClient code to Retrofit interfaces, shared configuration, and explicit response handling."
date: 2024-06-17 12:00:00 +0000
tags: [java, swing, refactoring, rest-client]
alt_url: /posts/java-swing-refactoring-retrofit2/
image:
  path: /assets/images/2024-06-15/java-swing-thumbnail.png
  alt: Java Swing restaurant information desktop application
---

> My Swing restaurant app repeated the same Apache HttpClient URL assembly, status checks, and Gson parsing in every endpoint. I moved those transport details into declarative **Retrofit 2 interfaces** and a shared **Kotlin `object`**, keeping UI and search logic readable.

> The examples below reflect the refactoring setup: **Retrofit 2.11.0, OkHttp 4.12.0, and mixed Kotlin/Java on the JVM**.
{: .prompt-info }

## 1. Where the original Apache HttpClient code broke down

Opening the original `build.gradle` showed how the client layer had grown during the course project: Apache HttpClient handled requests directly, while Gson, json-simple, and Jackson dependencies sat side by side in the same classpath.

```groovy
dependencies {
    implementation 'com.google.code.gson:gson:2.8.6'
    implementation 'com.squareup.okhttp3:okhttp:4.12.0'
    implementation 'com.squareup.okhttp3:logging-interceptor:4.12.0'
    implementation group: 'org.apache.httpcomponents', name: 'httpclient', version: '4.5.13'
    implementation 'com.googlecode.json-simple:json-simple:1.1.1'
    implementation 'com.fasterxml.jackson.datatype:jackson-datatype-jsr310:2.17.1'
}
```

The restaurant search class built every HTTP call by hand:

```java
public class SearchHTTP {


    Gson gson = new Gson();

    /**
     * Search stores by name and location
     *
     * @param store (name, location1, location2)
     * @return ArrayList<Store> store
     * @throws IOException
     * @author Namju Kim
     */
    public ArrayList<StoreDTO> searchStoreByNameWithLocation(StoreDTO store) throws IOException {
        // Construct the URL
        CloseableHttpClient Client = HttpClientBuilder.create().build();
        String baseURL = SingleTon.getBaseURL() + "/store/search-name";

        // Set request parameters
        HttpGet httpget = new HttpGet(baseURL);
        try {
            URI uri = new URIBuilder(httpget.getURI())
                    .addParameter("location1", store.getLocation1())
                    .addParameter("location2", store.getLocation2()) //Allow the location to be selected from a combo box
                    .addParameter("name", store.getName()).build();
            httpget.setURI(uri);
        } catch (URISyntaxException t) {
        }

        // Execute the GET request
        HttpResponse response = Client.execute(httpget);

        // Map the response to application objects
        if (response.getStatusLine().getStatusCode() == 200) {
            HttpEntity entity = response.getEntity();
            String responseBody = EntityUtils.toString(entity);
            ArrayList<StoreDTO> results = gson.fromJson(responseBody, new TypeToken<ArrayList<StoreDTO>>() {
            }.getType());
            System.out.println(results);
            return results;
        } else {
            return null;
        }
    }
}
```

Every new endpoint copied the same transport mechanics and the same subtle bugs:

- Each method constructed a fresh `CloseableHttpClient` without closing it, throwing away connection pooling and risking leaked sockets.
- `URISyntaxException` disappeared into an empty `catch` block, and any non-200 status returned `null` without surfacing why the request failed.
- Response body reading, `Gson` deserialization, and `System.out.println()` calls sat inline inside the search method.
- Optional query parameters required manual `null` checks every time a filter could be omitted.

Before choosing Retrofit 2, I compared the three practical JVM options for a desktop client:

| Criterion | `HttpURLConnection` (JDK built-in) | Apache HttpClient 4.5 | Retrofit 2 (+ OkHttp) |
| :--- | :--- | :--- | :--- |
| Extra dependencies | None (part of JDK) | `httpclient` dependency | `retrofit`, `okhttp`, and a converter |
| Request & query building | Manual URL encoding and stream handling | Repeated `URIBuilder` and `HttpGet` boilerplate | Declarative `@GET`, `@Query`, `@Header`, `@Body` annotations |
| JSON deserialization | Manual stream read and parser call | `EntityUtils` + explicit `Gson` parsing | Automatic DTO mapping through `Converter.Factory` |
| Pooling & request logging | Limited control beyond basic Keep-Alive | Requires explicit pool manager setup | Built-in OkHttp connection pool and `HttpLoggingInterceptor` |
| Best fit | 1–2 simple calls with zero external dependencies | Fine-grained proxy, retry, or low-level transport policies | Clients with multiple REST endpoints and repeated DTO mapping |

For an app with search, detail, registration, and IP-location endpoints, Retrofit 2 paid off immediately by turning verbose transport methods into readable interfaces. On the other hand, if a tool only hits a single fixed URL or needs low-level streaming over arbitrary runtime hosts, JDK 11+ `java.net.http.HttpClient` or plain OkHttp avoids adding a dynamic proxy layer you don't need.

## 2. Adding Retrofit 2 and selecting a converter

In `build.gradle`, I added Retrofit 2, `converter-gson`, and OkHttp with its logging interceptor.

```groovy
dependencies {
    // RESTful API
    implementation 'com.squareup.retrofit2:retrofit:2.11.0'
    implementation 'com.squareup.retrofit2:converter-gson:2.11.0'

    implementation 'com.squareup.okhttp3:okhttp:4.12.0'
    implementation 'com.squareup.okhttp3:logging-interceptor:4.12.0'
}
```

Like a Spring Data JPA repository, Retrofit lets you declare the HTTP contract on an interface and generates the runtime implementation through a dynamic proxy (`Proxy.newProxyInstance`) backed by OkHttp. Serialization and deserialization live in a pluggable `Converter.Factory`. This setup registers `converter-gson`, though you can swap in `converter-jackson` or `converter-moshi` as long as the converter matches the annotations on your DTO classes.

Adding `logging-interceptor` alongside `okhttp` also pays off immediately during refactoring. Attaching an `HttpLoggingInterceptor` at `Level.BASIC` or `Level.BODY` in development prints the resolved request URL, query parameters, status code, and raw JSON payload through OkHttp without scattering temporary `System.out.println()` statements across your Swing screens. When you ship the app, drop the interceptor level back to `Level.NONE` or `Level.BASIC` so tokens in `Authorization` headers don't end up in local log files.

## 3. Defining Retrofit interfaces and response DTOs

> This section uses the `ifconfig.co` IP-location endpoint alongside restaurant search and registration methods to show how Retrofit maps routes, queries, headers, and bodies.

Each endpoint returns a `Call<T>`, which gives callers a clear choice between synchronous and asynchronous execution. Calling `execute()` blocks the current thread until the response arrives, while `enqueue()` dispatches the HTTP call on OkHttp's background thread pool and invokes a callback when it finishes.

```kotlin
import restaurant.DTO.Ifconfig
import retrofit2.Call
import retrofit2.http.GET

/**
 * API for location data
 */
interface LocationRepository {
    /**
     * Look up location data for the IP address
     */
    @GET("/json")
    fun getIp(): Call<Ifconfig>
}
```

Query filters become nullable `@Query` parameters. When a caller passes `null` for an optional filter like `name` or `category`, Retrofit omits that query parameter from the request URL automatically instead of forcing `if` branches in every call site. The application still owns domain validation and decides what an omitted filter means.

```kotlin
/**
    * Find stores
    * @param latitude Latitude
    * @param longitude Longitude
    * @param name Store name
    * @param category Food category
    * @return Matching stores
    */
@GET("/store")
fun getStoreList(
    @Query("latitude") latitude: Double? = null,
    @Query("longitude") longitude: Double? = null,
    @Query("name") name: String? = null,
    @Query("category") category: FoodType? = null,
): Call<MutableList<StoreHeaderDto>>
```

Authenticated write endpoints combine `@Header` for bearer tokens with `@Body` for JSON payloads:

```kotlin
/**
    * Register a store
    * @param token User token
    * @param storeRequestDto Store details
    */
@POST("/store")
fun registerStore(
    @Header("Authorization") token: String,
    @Body storeRequestDto: StoreRequestDto
): Call<StoreHeaderDto>
```

To draft Kotlin DTOs quickly from sample JSON responses, tools like [Json to Kotlin Class](https://transform.tools/json-to-kotlin/) save repetitive typing. The historical `Ifconfig` DTO from the project maps several `snake_case` JSON fields:

```kotlin
import com.fasterxml.jackson.annotation.JsonProperty

data class Ifconfig(
    val ip: String,
    @JsonProperty("ip_decimal")
    val ipDecimal: Long,
    val country: String,
    @JsonProperty("country_iso")
    val countryIso: String,
    @JsonProperty("country_eu")
    val countryEu: Boolean,
    @JsonProperty("region_name")
    val regionName: String,
    @JsonProperty("region_code")
    val regionCode: String,
    @JsonProperty("zip_code")
    val zipCode: String,
    val city: String,
    val latitude: Double,
    val longitude: Double,
    @JsonProperty("time_zone")
    val timeZone: String,
    val asn: String,
    @JsonProperty("asn_org")
    val asnOrg: String,
    @JsonProperty("user_agent")
    val userAgent: UserAgent,
)

data class UserAgent(
    val product: String,
    val version: String,
    val comment: String,
    @JsonProperty("raw_value")
    val rawValue: String,
)
```

Pay close attention to the annotation mismatch in that historical snippet: the DTO uses Jackson's `@JsonProperty`, whereas `RetrofitProvider` registers `GsonConverterFactory`. Gson ignores `@JsonProperty` and looks for `@SerializedName` (or a `LOWER_CASE_WITH_UNDERSCORES` naming policy). If you keep Jackson annotations on your DTOs, pair them with `converter-jackson` so `snake_case` fields like `region_name` and `time_zone` don't deserialize as `null`.

## 4. Sharing the Retrofit client through a Kotlin `object`

Because `Retrofit` and its underlying `OkHttpClient` manage a connection pool and dispatcher threads, creating a new instance on every call wastes resources. A Kotlin `object` initializes the client once per JVM and exposes the generated `LocationRepository` proxy cleanly to both Kotlin and Java callers.

```kotlin
import restaurant.api.LocationRepository
import restaurant.api.StoreRepository
import restaurant.api.UserRepository
import retrofit2.Retrofit
import retrofit2.converter.gson.GsonConverterFactory


object RetrofitProvider {

    private fun locationServer(): Retrofit {
        return Retrofit.Builder()
            .baseUrl("https://ifconfig.co/")
            .addConverterFactory(GsonConverterFactory.create())
            .build()
    }

    val locationRepository: LocationRepository = locationServer().create(LocationRepository::class.java)
}

```

A global `object` singleton keeps wiring short, but it has a clear trade-off for testing: classes that reach directly into `RetrofitProvider.INSTANCE` are harder to unit-test with fake responses or a local mock server. As the client grows, injecting `LocationRepository` through constructors and limiting `RetrofitProvider` to the application's startup wiring gives you both connection reuse and clean test isolation.

## 5. Calling the API from Java and handling the Swing EDT

From Java, a Kotlin `object` is accessed through its generated `INSTANCE` field. The `main` method below runs a blocking call to verify the location lookup and logs the parsed fields.

```java
@Slf4j
public class App {
    public static void main(String[] args) throws IOException {
        LocationRepository locationRepository = RetrofitProvider.INSTANCE.getLocationRepository();
        Auth.INSTANCE.setLocation(locationRepository.getIp().execute().body());
        log.info("IP : {}", Auth.INSTANCE.getLocation().getIp());
        log.info("Country: {}", Auth.INSTANCE.getLocation().getCountry());
        log.info("Latitude : {}", Auth.INSTANCE.getLocation().getLatitude());
        log.info("Longitude : {}", Auth.INSTANCE.getLocation().getLongitude());
    }
}
```

Running the entry point printed the parsed location fields from the API response:

![Location lookup output with the IP address blurred](/assets/images/2024-06-17/screenshot-1.png)
_Figure 1. The location response with its IP address blurred._

> Never call `call.execute()` directly inside a Swing `ActionListener`: blocking the Event Dispatch Thread (EDT) freezes painting and user input until the network returns or times out. Run requests through `call.enqueue()` or a `SwingWorker`, then marshal UI updates back onto the EDT with `SwingUtilities.invokeLater(...)`. Also remember that HTTP 4xx and 5xx responses don't throw `IOException` in Retrofit—check `response.isSuccessful()` and guard against a `null` `body()` before storing the result in shared state.
{: .prompt-warning }

I also wrote up additional Retrofit annotation and interceptor examples in a separate post: [Retrofit usage notes (Korean)](https://gdsc-deu.github.io/blog/2024/05/27/Retrofit2.html).

## Takeaways and verification checklist

![Retrofit interface beside the older Apache HttpClient code](/assets/images/2024-06-17/screenshot-2.png)
_Figure 2. The Retrofit interface and the earlier request-building implementation._

Moving the Swing app from manual Apache HttpClient calls to Retrofit 2 separated HTTP verbs, query parameters, and response types from the view and controller code. Reviewing an endpoint now means reading a five-line interface method instead of tracing string concatenation and `EntityUtils` boilerplate.

Before deleting the legacy HTTP client classes after a Retrofit migration, check these four items:

- [ ] Reuse a single `Retrofit` and `OkHttpClient` configuration instead of constructing clients per request.
- [ ] Verify that your `Converter.Factory` (Gson vs. Jackson) matches the serialization annotations on your DTOs, especially for `snake_case` fields.
- [ ] Keep all Swing UI network calls off the EDT using `enqueue()` or `SwingWorker`, updating components via `SwingUtilities.invokeLater()`.
- [ ] Test a 200 response, a non-success 4xx/5xx status (`!response.isSuccessful()`), a `null` body, and an omitted optional `@Query` parameter.

{% linkpreview "https://github.com/square/retrofit" %}
{% linkpreview "https://github.com/square/okhttp" %}
